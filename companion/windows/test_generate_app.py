import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import generate_app


class GenerateAppTests(unittest.TestCase):
    def test_cloud_proxy_blocks_generation(self):
        with patch.object(generate_app, "request", return_value={"remote_model": "cloud", "model_info": {"x": 1}}) as request:
            with self.assertRaisesRegex(ValueError, "local weights"):
                generate_app.generate("cloud", "an app")
            self.assertEqual(request.call_count, 1)

    def test_model_output_has_no_tool_calls(self):
        metadata = {"model_info": {"architecture": "qwen"}}
        response = {"done": True, "message": {"content": json.dumps({"main_py": "print('ok')"}), "tool_calls": [{"name": "shell"}]}}
        with patch.object(generate_app, "request", side_effect=[metadata, response]):
            with self.assertRaisesRegex(ValueError, "tool-free"):
                generate_app.generate("local", "an app")

    def test_package_preserves_source_without_executing_it(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output = root / "app.vbdl"
            marker = root / "executed.txt"
            source = f"open({str(marker)!r}, 'w').write('executed')\n"
            self.assertEqual(generate_app.package_source(source, output), output.resolve())
            self.assertTrue(output.read_bytes().startswith(b"VBDL1"))
            self.assertEqual((root / "app.source/main.py").read_text(), source)
            self.assertFalse(marker.exists())
            with self.assertRaises(FileExistsError):
                generate_app.package_source("print(1)", output)

    def test_invalid_syntax_does_not_create_package(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "app.vbdl"
            with self.assertRaises(SyntaxError):
                generate_app.package_source("def invalid!", output)
            self.assertFalse(output.exists())


if __name__ == "__main__":
    unittest.main()
