import io
from pathlib import Path
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch
from urllib.error import HTTPError

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from generate_public_health_interpretation import ollama_generate


class OllamaHTTPDiagnosticsTests(unittest.TestCase):
    def test_http_error_preserves_status_and_logs_only_error_field(self):
        for body, expected in (
            (b'{"error":"runner could not load\\ntry another allocation","other":"ignore me"}',
             "Ollama HTTP 500 server error: runner could not load try another allocation"),
            (b'<html>proxy error</html>', ""),
        ):
            with self.subTest(body=body):
                response = HTTPError("http://localhost/api/chat", 500, "Internal Server Error",
                                     hdrs=None, fp=io.BytesIO(body))
                stderr = io.StringIO()
                with patch("urllib.request.urlopen", side_effect=response), redirect_stdout(io.StringIO()), redirect_stderr(stderr):
                    with self.assertRaises(HTTPError) as raised:
                        ollama_generate("http://localhost/api/chat", "model", "system", "prompt", 10)
                self.assertIs(raised.exception, response)
                self.assertEqual(stderr.getvalue().strip(), expected)


if __name__ == "__main__":
    unittest.main()
