#!/usr/bin/env python3
"""Minimal Cohere-compatible rerank server backed by a local BGE reranker.

Used by the WSL-hosted WeKnora stack through ``host.docker.internal``. The
service implements the subset of the Cohere ``/rerank`` protocol that WeKnora's
``generic`` rerank provider calls:

    POST /rerank
    {"query": "...", "documents": ["...", "..."]}
    -> {"results": [{"index": 0, "relevance_score": 0.91}, ...]}

Scores are sigmoid probabilities in 0..1, so the WeKnora model row must use
``score_scale: probability`` (the protocol default).
"""
from __future__ import annotations

import gc
import json
import os
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Dict, List

import torch
from transformers import AutoModelForSequenceClassification, AutoTokenizer

MODEL_DIR = Path(
    os.environ.get(
        "RERANK_MODEL_DIR",
        str(Path.home() / "trading/labs/weknora-p0/models/bge-reranker-v2-m3"),
    )
)
MODEL_NAME = os.environ.get("RERANK_MODEL_NAME", "BAAI/bge-reranker-v2-m3")
HOST = os.environ.get("RERANK_HOST", "0.0.0.0")
PORT = int(os.environ.get("RERANK_PORT", "18766"))
MAX_LEN = int(os.environ.get("RERANK_MAX_LEN", "1024"))
BATCH = int(os.environ.get("RERANK_BATCH", "8"))
MAX_DOCUMENTS = int(os.environ.get("RERANK_MAX_DOCUMENTS", "256"))
MAX_BODY_BYTES = int(os.environ.get("RERANK_MAX_BODY_BYTES", "16000000"))
LOG_FILE = Path(
    os.environ.get("RERANK_LOG_FILE", str(Path.home() / "trading/logs/rerank_server.log"))
)

torch.set_num_threads(int(os.environ.get("RERANK_THREADS", "8")))
DEVICE = os.environ.get("RERANK_DEVICE") or (
    "cuda" if torch.cuda.is_available() else "cpu"
)
DTYPE = torch.float16 if DEVICE == "cuda" else torch.float32

LOG_FILE.parent.mkdir(parents=True, exist_ok=True)


def log(msg: str) -> None:
    line = f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}"
    with LOG_FILE.open("a", encoding="utf-8") as fh:
        fh.write(line + "\n")
    print(line, flush=True)


log(f"loading model={MODEL_NAME} dir={MODEL_DIR} device={DEVICE} dtype={DTYPE}")
tokenizer = AutoTokenizer.from_pretrained(str(MODEL_DIR))
model = (
    AutoModelForSequenceClassification.from_pretrained(str(MODEL_DIR), dtype=DTYPE)
    .to(DEVICE)
    .eval()
)
log("model loaded")
lock = threading.Lock()


def rerank(query: str, documents: List[str], top_n: int | None = None) -> List[Dict[str, Any]]:
    """Score (query, document) pairs and return results sorted by score."""
    if not documents:
        return []
    scores: List[float] = []
    with lock, torch.inference_mode():
        for start in range(0, len(documents), BATCH):
            batch_docs = documents[start : start + BATCH]
            pairs = [[query, str(doc)] for doc in batch_docs]
            inputs = tokenizer(
                pairs,
                padding=True,
                truncation=True,
                max_length=MAX_LEN,
                return_tensors="pt",
            ).to(DEVICE)
            logits = model(**inputs, return_dict=True).logits.view(-1).float()
            scores.extend(torch.sigmoid(logits).cpu().tolist())
            del inputs, logits
    results = [
        {
            "index": i,
            "relevance_score": float(score),
            "score": float(score),
        }
        for i, score in enumerate(scores)
    ]
    results.sort(key=lambda item: item["relevance_score"], reverse=True)
    if top_n is not None and top_n > 0:
        results = results[:top_n]
    return results


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args: Any) -> None:  # silence default access log
        pass

    def _send(self, code: int, obj: Dict[str, Any]) -> None:
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:  # noqa: N802 (stdlib naming)
        if self.path.startswith("/health"):
            self._send(
                200,
                {
                    "status": "ok",
                    "model": MODEL_NAME,
                    "device": DEVICE,
                    "dtype": str(DTYPE),
                },
            )
        else:
            self._send(404, {"error": "not found"})

    def do_POST(self) -> None:  # noqa: N802 (stdlib naming)
        path = self.path.split("?", 1)[0].rstrip("/")
        if not path.endswith("/rerank"):
            self._send(404, {"error": "not found"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length > MAX_BODY_BYTES:
                self._send(413, {"error": "request body too large"})
                return
            raw = self.rfile.read(length) if length else b"{}"
            req = json.loads(raw)
            query = req.get("query")
            documents = req.get("documents")
            if not isinstance(query, str) or not query.strip():
                self._send(400, {"error": "query must be a non-empty string"})
                return
            if not isinstance(documents, list) or not all(
                isinstance(doc, str) for doc in documents
            ):
                self._send(400, {"error": "documents must be a list of strings"})
                return
            if len(documents) > MAX_DOCUMENTS:
                self._send(
                    400,
                    {"error": f"too many documents (max {MAX_DOCUMENTS})"},
                )
                return
            top_n = req.get("top_n")
            started = time.time()
            results = rerank(query, documents, int(top_n) if top_n else None)
            elapsed = time.time() - started
            log(
                f"req docs={len(documents)} top_n={top_n} "
                f"model={req.get('model')} sec={elapsed:.3f}"
            )
            self._send(
                200,
                {
                    "model": req.get("model") or MODEL_NAME,
                    "results": results,
                    "usage": {"total_tokens": 0},
                },
            )
        except Exception as exc:  # keep the service alive on bad input
            log(f"ERROR {type(exc).__name__}: {exc}")
            self._send(500, {"error": {"message": str(exc)}})
        finally:
            gc.collect()
            if torch.cuda.is_available():
                torch.cuda.empty_cache()


if __name__ == "__main__":
    log(f"listening on {HOST}:{PORT}")
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()
