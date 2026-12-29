# SPDX-License-Identifier: MIT
"""Deterministic source-derived text for an explicitly declared provider fixture.

This is a controlled transport representation, not a vendor extraction result,
an oracle answer, or the production application's HTML converter.
"""
from html.parser import HTMLParser
import re


class _Text(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.parts = []
        self.hidden = 0

    def handle_starttag(self, tag, attrs):
        if tag in {'script', 'style', 'nav'}:
            self.hidden += 1
        if self.hidden:
            return
        if tag in {'p', 'div', 'li', 'tr', 'h1', 'h2', 'h3', 'h4', 'br', 'pre'}:
            self.parts.append('\n')
        elif tag in {'td', 'th'}:
            self.parts.append(' | ')

    def handle_endtag(self, tag):
        if tag in {'script', 'style', 'nav'} and self.hidden:
            self.hidden -= 1
        elif not self.hidden and tag in {'p', 'div', 'li', 'tr', 'h1', 'h2', 'h3', 'h4', 'pre'}:
            self.parts.append('\n')

    def handle_data(self, data):
        if not self.hidden:
            self.parts.append(data)


def source_text_v1(html):
    parser = _Text()
    parser.feed(html)
    parser.close()
    lines = [re.sub(r'\s+', ' ', line).strip() for line in ''.join(parser.parts).splitlines()]
    return '\n'.join(line for line in lines if line) + '\n'
