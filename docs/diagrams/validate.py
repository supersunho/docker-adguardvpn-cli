#!/usr/bin/env python3
"""Validate the README's generated SVG diagrams without modifying the checkout."""

import contextlib
import io
import re
import runpy
import shutil
import sys
import tempfile
from html.parser import HTMLParser
from pathlib import Path
from xml.etree import ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
SVG_NS = '{http://www.w3.org/2000/svg}'
SVG_ATTRIBUTES = {
    'svg': 'width height viewBox role aria-labelledby',
    'title': 'id',
    'desc': 'id',
    'g': 'font-family transform fill stroke stroke-width stroke-linecap stroke-linejoin',
    'rect': 'x y width height rx fill stroke stroke-width stroke-dasharray',
    'path': 'd fill stroke stroke-width stroke-linecap stroke-linejoin stroke-dasharray',
    'text': 'x y font-size font-weight text-anchor fill font-family',
    'circle': 'cx cy r fill',
}
PAINT = re.compile(r'#[0-9a-fA-F]{6}|none')


class ValidationError(ValueError):
    pass


class StaticSVG(ET.TreeBuilder):
    def doctype(self, name, pubid, system):
        raise ValidationError('DOCTYPE declarations are not allowed')

    def pi(self, target, text):
        raise ValidationError('XML processing instructions are not allowed')


def svg_geometry(path):
    try:
        root = ET.fromstring(path.read_bytes(), parser=ET.XMLParser(target=StaticSVG()))
        if root.tag != SVG_NS + 'svg':
            raise ValidationError('expected an SVG root element')
        for element in root.iter():
            name = element.tag.removeprefix(SVG_NS)
            if element.tag != SVG_NS + name or name not in SVG_ATTRIBUTES:
                raise ValidationError(f'unexpected SVG element {element.tag}')
            for key, value in element.attrib.items():
                if key not in SVG_ATTRIBUTES[name].split():
                    raise ValidationError(f'unexpected attribute {key} on {name}')
                if key in {'fill', 'stroke'} and not PAINT.fullmatch(value):
                    raise ValidationError(f'expected a palette color or none for {key}')
        width, height = (root.get(key, '') for key in ('width', 'height'))
        view_box = root.get('viewBox', '').split()
        if width != '760' or not re.fullmatch(r'[1-9][0-9]*', height) or view_box != ['0', '0', width, height]:
            raise ValidationError('expected a 760-wide viewBox matching the SVG dimensions')
        return width, height, view_box
    except (ET.ParseError, ValidationError) as error:
        raise ValidationError(f'{path.name}: {error}') from error


class ReadmePictures(HTMLParser):
    def __init__(self):
        super().__init__()
        self.pictures = []
        self.current = None

    def handle_starttag(self, tag, attrs):
        if tag == 'picture':
            if self.current is not None:
                raise ValidationError('README.md: nested picture elements')
            self.current = []
        elif tag in {'source', 'img'} and self.current is not None:
            self.current.append((tag, {key: value or '' for key, value in attrs}))

    def handle_endtag(self, tag):
        if tag == 'picture':
            if self.current is None:
                raise ValidationError('README.md: unexpected closing picture tag')
            self.pictures.append(self.current)
            self.current = None


def validate_readme(slugs):
    parser = ReadmePictures()
    parser.feed((ROOT / 'README.md').read_text(encoding='utf-8'))
    parser.close()
    if parser.current is not None:
        raise ValidationError('README.md: unclosed picture element')

    expected = {f'docs/images/{slug}.svg' for slug in slugs}
    seen = set()
    for picture in parser.pictures:
        if [tag for tag, _ in picture] != ['source', 'source', 'img']:
            raise ValidationError('README.md: expected dark source, light source, then fallback img')
        dark, light, fallback = (attrs for _, attrs in picture)
        path = fallback.get('src', '')
        if path not in expected or path in seen:
            raise ValidationError(f'README.md: unexpected or duplicate diagram path {path!r}')
        if (dark.get('srcset'), dark.get('media')) != (f'{path[:-4]}-dark.svg', '(prefers-color-scheme: dark)'):
            raise ValidationError(f'README.md: incorrect dark source for {path}')
        if (light.get('srcset'), light.get('media')) != (path, '(prefers-color-scheme: light)'):
            raise ValidationError(f'README.md: incorrect light source for {path}')
        if not fallback.get('alt', '').strip() or fallback.get('width') != '760':
            raise ValidationError(f'README.md: expected alt text and width="760" for {path}')
        seen.add(path)
    require_files('README.md', seen, expected)


def require_files(label, actual, expected):
    if actual != expected:
        missing = ', '.join(sorted(expected - actual)) or 'none'
        extra = ', '.join(sorted(actual - expected)) or 'none'
        raise ValidationError(f'{label}: missing {missing}. Unexpected {extra}.')


def regenerate(directory):
    script = directory / 'diagrams' / 'render.py'
    script.parent.mkdir(parents=True)
    shutil.copyfile(ROOT / 'docs/diagrams/render.py', script)
    with contextlib.redirect_stdout(io.StringIO()):
        namespace = runpy.run_path(str(script), run_name='__main__')
    outputs = {path.name: path.read_bytes() for path in (directory / 'images').glob('*.svg')}
    return set(namespace['DIAGRAMS']), outputs


def validate():
    with tempfile.TemporaryDirectory() as temporary:
        slugs, generated = regenerate(Path(temporary) / 'first')
        _, regenerated = regenerate(Path(temporary) / 'second')
    if not slugs or generated != regenerated:
        raise ValidationError('render.py: expected nonempty, deterministic diagram output')
    expected = {f'{slug}{suffix}.svg' for slug in slugs for suffix in ('', '-dark')}
    require_files('render.py output', set(generated), expected)
    images = ROOT / 'docs/images'
    require_files('docs/images', {path.name for path in images.glob('*.svg')}, expected)
    validate_readme(slugs)
    for slug in sorted(slugs):
        light, dark = (images / f'{slug}{suffix}.svg' for suffix in ('', '-dark'))
        if svg_geometry(light) != svg_geometry(dark):
            raise ValidationError(f'{slug}: light and dark dimensions differ')
        for path in (light, dark):
            if path.read_bytes() != generated[path.name]:
                raise ValidationError(f'{path.name}: differs from render.py output. Run python3 docs/diagrams/render.py.')
    print(f'Validated {len(slugs)} README diagrams and {len(expected)} reproducible SVG files.')


if __name__ == '__main__':
    try:
        validate()
    except (OSError, ValidationError) as error:
        sys.exit(str(error))
