#!/usr/bin/env python3
# vim: set sts=4 ts=8 sw=4 tw=99 et:
"""Generates version_gen.inc from plugin-metadata.json.

Source2Mod's samples' tools/version_gen.py, for a script: plugin-metadata.json is the
one place the plugin's name, author, description and version live, and this
turns it into the defines myinfo is filled from. Both build systems call in
here -- CMake runs this as a script, AMBuild imports render() and feeds the
result to builder.AddOutputFile() so a metadata edit retriggers the compile.

A version string may contain:
  {{semver}}         SEMVER from the environment (the release CI sets it),
                     "Local" otherwise
  {{github-sha}}     GITHUB_SHA_SHORT from the environment, "Local" otherwise
  {{git-shorthash}}  the short hash of the working tree it is generated from,
                     or "0" outside a git checkout
"""

import argparse
import json
import os
import subprocess
import sys

FIELDS = [
    ('display_name', 'PLUGIN_DISPLAY_NAME'),
    ('description', 'PLUGIN_DESCRIPTION'),
    ('author', 'PLUGIN_AUTHOR'),
    ('url', 'PLUGIN_URL'),
    ('version', 'PLUGIN_FULL_VERSION'),
]


def git_shorthash(path):
    try:
        out = subprocess.run(['git', 'rev-parse', '--short', 'HEAD'],
                             cwd=path, capture_output=True, text=True, timeout=10)
        if out.returncode == 0:
            return out.stdout.strip() or '0'
    except Exception:
        pass
    return '0'


def env_or_local(name):
    value = os.environ.get(name, '')
    return value if value else 'Local'


def load(metadata_path):
    with open(metadata_path, 'r', encoding='utf-8') as fp:
        return json.load(fp)


def render(metadata, shorthash='0'):
    tokens = {
        '{{semver}}': env_or_local('SEMVER'),
        '{{github-sha}}': env_or_local('GITHUB_SHA_SHORT'),
        '{{git-shorthash}}': shorthash,
    }

    # SourcePawn's preprocessor has no #ifndef; an include guard is
    # "#if defined ... #endinput".
    lines = [
        '/* Generated from plugin-metadata.json -- do not edit. */',
        '',
        '#if defined _plugin_metadata_information_included',
        ' #endinput',
        '#endif',
        '#define _plugin_metadata_information_included',
        '',
    ]

    width = max(len(define) for _, define in FIELDS)

    for key, define in FIELDS:
        value = str(metadata.get(key, ''))
        for token, replacement in tokens.items():
            value = value.replace(token, replacement)
        value = value.replace('\\', '\\\\').replace('"', '\\"')
        lines.append('#define {} "{}"'.format(define.ljust(width), value))

    lines.append('')
    return '\n'.join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--metadata', required=True, help='path to plugin-metadata.json')
    parser.add_argument('--output', required=True, help='path of the version_gen.inc to write')
    args = parser.parse_args()

    metadata = load(args.metadata)
    text = render(metadata, git_shorthash(os.path.dirname(os.path.abspath(args.metadata))))

    os.makedirs(os.path.dirname(os.path.abspath(args.output)), exist_ok=True)

    # Only rewrite on change, so an unchanged metadata file does not force a rebuild.
    if os.path.exists(args.output):
        with open(args.output, 'r', encoding='utf-8') as fp:
            if fp.read() == text:
                return 0

    with open(args.output, 'w', encoding='utf-8') as fp:
        fp.write(text)
    return 0


if __name__ == '__main__':
    sys.exit(main())
