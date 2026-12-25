#!/usr/bin/env python3
"""Leave services out of Homepage's services.yaml. Used by install.sh; prints the new file.

  drop <file> <name>...            without these services or groups
  prune <yours> <last> <new>       your own version of the file, without the entries that the installer
                                   wrote last time (<last>), that you didn't change, and that it no
                                   longer writes (<new>). Everything else stays exactly as it is.
"""
import re
import sys


def parse(path):
    """-> [[group name, [[service name or None, lines], ...]], ...]; joined back it's the same text"""
    groups = [[None, [[None, []]]]]
    with open(path, encoding="utf-8") as f:
        for line in f.read().splitlines():
            group = re.fullmatch(r"- (.+):\s*", line)
            service = re.fullmatch(r"    - (.+):\s*", line)
            if group:
                groups.append([group[1], [[None, [line]]]])
            elif service and groups[-1][0] is not None:
                groups[-1][1].append([service[1], [line]])
            else:
                groups[-1][1][-1][1].append(line)
    return groups


def text(service):
    return "\n".join(line.rstrip() for line in service[1]).strip()


def without(groups, unwanted):
    """Removes the services for which unwanted(group, service), and groups that end up empty."""
    out = []
    for name, services in groups:
        kept = [s for s in services if s[0] is None or not unwanted(name, s)]
        if len(kept) == len(services) or len(kept) > 1:
            out += [line for s in kept for line in s[1]]
    return "\n".join(out).rstrip() + "\n"


def main():
    cmd, path, args = sys.argv[1], sys.argv[2], sys.argv[3:]
    if cmd == "drop":
        result = without(parse(path), lambda group, s: group in args or s[0] in args)
    elif cmd == "prune":
        last, new = ({(g, s[0]): text(s) for g, services in parse(p) for s in services if s[0]} for p in args)
        result = without(parse(path), lambda group, s: (group, s[0]) not in new and last.get((group, s[0])) == text(s))
    else:
        sys.exit(__doc__)
    sys.stdout.write(result)


if __name__ == "__main__":
    main()
