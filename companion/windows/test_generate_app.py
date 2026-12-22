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

    def test_definition_only_app_calls_main(self):
        source = "import violet\ndef main():\n    print('hello')\n"
        fixed = generate_app.ensure_entrypoint(source)
        self.assertIn('if __name__ == "__main__":\n    main()', fixed)
        self.assertEqual(generate_app.ensure_entrypoint(fixed), fixed)
        self.assertEqual(generate_app.ensure_entrypoint("def main():\n    pass\nmain()\n"), "def main():\n    pass\nmain()\n")

    def test_syntax_repair_runs_at_most_twice(self):
        with patch.object(generate_app, "generate", return_value="def invalid!"):
            with patch.object(generate_app, "repair", return_value="print('fixed')") as repair:
                self.assertEqual(generate_app.generate_checked("local", "app"), "print('fixed')")
                self.assertEqual(repair.call_count, 1)
            with patch.object(generate_app, "repair", return_value="def still_invalid!") as repair:
                with self.assertRaises(SyntaxError):
                    generate_app.generate_checked("local", "app")
                self.assertEqual(repair.call_count, 2)

    def test_invalid_syntax_does_not_create_package(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "app.vbdl"
            with self.assertRaises(SyntaxError):
                generate_app.package_source("def invalid!", output)
            self.assertFalse(output.exists())


if __name__ == "__main__":
    unittest.main()
