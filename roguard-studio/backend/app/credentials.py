"""Read named settings from Studio's private local files."""
import os
import shlex


def integration_token(studio, allow_file=True):
    return local_setting('STUDIO_INTEGRATION_TOKEN', studio / '.env' if allow_file else None)


def local_setting(name, path):
    if name in os.environ:
        return os.environ[name]
    if path is None or not path.is_file():
        return ''
    value=''
    for line in path.read_text().splitlines():
        key,separator,raw=line.strip().removeprefix('export ').partition('=')
        if separator and key.strip()==name:
            value=' '.join(shlex.split(raw,comments=True))
    return value
