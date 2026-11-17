"""Check that invalid model output cannot replace meeting notes."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

RENDER = Path(__file__).with_name('meeting-render.sh')
VALID = '<div class="intro-card"><p>' + 'Meeting summary. ' * 10 + '</p></div><section class="section"><h2>Discussion</h2><p>Complete notes.</p></section>'

class RenderTest(unittest.TestCase):
    def render(self, body, success):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            mock = root / 'claude'
            mock.write_text('#!/bin/sh\ncat "$MODEL_RESPONSE"\n')
            mock.chmod(0o755)
            response = root / 'response'
            response.write_text(body)
            source = root / 'transcript'
            source.write_text('Original transcript')
            output = root / 'meeting.html'
            output.write_text('Existing valid notes')
            env = dict(os.environ, PATH=str(root) + os.pathsep + os.environ['PATH'], MODEL_RESPONSE=str(response))
            result = subprocess.run(['bash', str(RENDER), str(source), str(output), 'Meeting', '2026-11-13'], env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode == 0, success, result.stderr)
            if success:
                self.assertIn(body, output.read_text())
            else:
                self.assertEqual(output.read_text(), 'Existing valid notes')
                self.assertNotIn('HTML 已生成', result.stdout)

    def test_plain_text_failure(self):
        self.render("My output stopped partway through section 9 and was not finished.", False)

    def test_truncated_html(self):
        self.render(VALID[:-10], False)

    def test_empty_output(self):
        self.render('', False)

    def test_markdown_wrapper(self):
        self.render('```html\n' + VALID + '\n```', False)

    def test_script_output(self):
        self.render(VALID + '<script>alert(1)</script>', False)

    def test_scientific_notation(self):
        self.render(VALID.replace("Complete notes.", "H<sub>2</sub>O and 10<sup>3</sup> samples."), True)

    def test_complete_html(self):
        self.render(VALID, True)

if __name__ == '__main__':
    unittest.main()
