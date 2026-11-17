"""Reject incomplete HTML fragments before the renderer writes a page."""
from html.parser import HTMLParser
import sys

class BodyParser(HTMLParser):
    allowed = set('div p span section h2 h3 h4 strong em blockquote ul ol li table thead tbody tfoot tr th td caption br hr code a sub sup'.split())
    void = {'br', 'hr'}

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.stack = []
        self.intro = False
        self.section = False
        self.heading = False
        self.text = []

    def handle_starttag(self, tag, attrs):
        if tag not in self.allowed:
            raise ValueError(f'Unexpected tag: {tag}')
        for key, value in attrs:
            if key.startswith('on') or (key == 'href' and (value or '').strip().lower().startswith(('javascript:', 'data:'))):
                raise ValueError(f'Unsafe attribute: {key}')
        classes = dict(attrs).get('class', '').split()
        self.intro |= tag == 'div' and 'intro-card' in classes
        self.section |= tag == 'section' and 'section' in classes
        self.heading |= tag == 'h2' and 'section' in self.stack
        if tag not in self.void:
            self.stack.append(tag)

    def handle_endtag(self, tag):
        if not self.stack or self.stack.pop() != tag:
            raise ValueError(f'Unmatched closing tag: {tag}')

    def handle_data(self, data):
        if data.strip() and not self.stack:
            raise ValueError('Text outside HTML elements')
        self.text.append(data.strip())

    def validate(self, body):
        self.feed(body)
        self.close()
        if self.stack:
            raise ValueError('Unclosed HTML elements')
        if not (self.intro and self.section and self.heading):
            raise ValueError('Missing introduction or meeting sections')
        if len(''.join(self.text)) < 100:
            raise ValueError('Meeting body is too short')

if __name__ == '__main__':
    try:
        BodyParser().validate(sys.stdin.read())
    except ValueError as error:
        print(f'ERROR: Invalid meeting HTML: {error}', file=sys.stderr)
        sys.exit(1)
