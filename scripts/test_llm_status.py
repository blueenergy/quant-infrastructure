#!/usr/bin/env python3
"""Unit tests for scripts/llm-status.py (stdlib unittest).

只测 classify_qnaigc：七牛的 429 有两种完全不同的含义（TPD 日额度 vs RPM 限流），
分类错了就会给出「账号可用 / 不可用」的错误结论。

运行:
    python3 -m unittest discover -s scripts -p "test_llm_status.py"
"""

from __future__ import annotations

import importlib.util
import pathlib
import unittest

# 脚本名带连字符（llm-status.py），不能直接 import，按路径加载
_SPEC = importlib.util.spec_from_file_location(
    "llm_status", pathlib.Path(__file__).with_name("llm-status.py")
)
assert _SPEC and _SPEC.loader
llm_status = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(llm_status)

classify_qnaigc = llm_status.classify_qnaigc


def qnaigc_error(message: str) -> dict:
    return {"error": {"message": message, "type": "error"}}


class ClassifyQnaigcTests(unittest.TestCase):
    def test_200_is_usable(self):
        self.assertEqual(classify_qnaigc(200, {"usage": {}}, ""), "可用")

    def test_tpd_is_daily_quota_not_rpm(self):
        # TPD = 每日 token 额度，见底要等北京时间 00:00 重置
        text = classify_qnaigc(
            429,
            qnaigc_error("UID rate limit reached for TPD (domestic) for UID"),
            "",
        )
        self.assertIn("TPD", text)
        self.assertIn("00:00", text)
        self.assertNotIn("RPM", text)

    def test_rpm_is_per_minute_limit(self):
        text = classify_qnaigc(
            429, qnaigc_error("rate limit reached for RPM (request_id: chatcmpl-x)"), ""
        )
        self.assertIn("RPM", text)
        self.assertNotIn("TPD", text)

    def test_banned_account_is_distinguished_from_rate_limit(self):
        text = classify_qnaigc(
            403, qnaigc_error("Account is suspended (request_id: chatcmpl-y)"), ""
        )
        self.assertIn("封禁", text)

    def test_other_403_stays_as_auth_failure(self):
        text = classify_qnaigc(403, qnaigc_error("no permission"), "")
        self.assertIn("403", text)
        self.assertNotIn("封禁", text)

    def test_model_not_found_is_a_400_not_an_outage(self):
        text = classify_qnaigc(400, qnaigc_error('Model "x" does not exist'), "")
        self.assertIn("400", text)
        self.assertIn("does not exist", text)

    def test_unparseable_body_still_reports_status(self):
        text = classify_qnaigc(500, None, "<html>bad gateway</html>")
        self.assertIn("500", text)
        self.assertIn("bad gateway", text)

    def test_connection_failure_is_reported_verbatim(self):
        text = classify_qnaigc(0, None, "连接失败: timed out")
        self.assertIn("timed out", text)


if __name__ == "__main__":
    unittest.main()
