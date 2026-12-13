"""Run Flutter tests including generated locale bindings against the ARB catalogues."""
import json
from pathlib import Path
import re
import subprocess
import tempfile

APP = Path(__file__).resolve().parents[1]
L10N = APP / 'lib/l10n'


def catalogue_test():
    # Flutter has no reflection. Generate statically typed calls from the
    # public interface, but derive the expected text from the source ARBs.
    interface = (L10N / 'app_localizations.dart').read_text()
    bindings = dict(re.findall(r'  String (?:get )?(\w+)(\([^;]*?\))?;', interface))
    yield "import 'package:flutter_test/flutter_test.dart';"
    yield "import 'package:dropdrawer_app/l10n/l10n.dart';"
    yield 'void main() {'
    for lang, locale in [('en', 'english'), ('zh', 'chinese')]:
        messages = json.loads((L10N / f'app_{lang}.arb').read_text())
        keys = {k for k in messages if not k.startswith('@')}
        if keys != bindings.keys():
            raise ValueError(f'Stale generated translations: {keys ^ bindings.keys()}')
        yield f"test('Compiled {lang} messages match source translations', () {{"
        yield f'AppLocale.apply(AppLanguage.{locale});'
        for key, signature in bindings.items():
            params = re.findall(r'(\w+)\s+(\w+)', signature)
            message = messages[key]
            for count in ([1, 3] if 'plural,' in message else [3]):
                values = {name: count if kind == 'int' else f'[{name}]' for kind, name in params}
                expected = re.sub(r'\{\w+, plural, =1\{(.*?)\} other\{(.*)\}\}',
                                  lambda m: m[1 if count == 1 else 2], message)
                for name, value in values.items():
                    expected = expected.replace('{' + name + '}', str(value))
                args = ', '.join(json.dumps(v) for v in values.values())
                call = key + (f'({args})' if signature else '')
                literal = json.dumps(expected, ensure_ascii=False).replace('$', r'\$')
                yield f"expect(l10n.{call}, {literal}, reason: '{key}');"
        yield '});'
    yield '}'


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(dir=APP / 'test', prefix='catalogue_') as folder:
        (Path(folder) / 'catalogue_test.dart').write_text('\n'.join(catalogue_test()))
        subprocess.run(['flutter', 'test', '--no-pub', '--coverage', '-j', '2', '-r', 'expanded'],
                       cwd=APP, check=True)
    lines = [line for line in (APP / 'coverage/lcov.info').read_text().splitlines()
             if line.startswith('DA:')]
    hit = sum(int(line.split(',')[1]) > 0 for line in lines)
    print(f'Flutter lines: {hit}/{len(lines)} ({hit / len(lines):.2%})')
