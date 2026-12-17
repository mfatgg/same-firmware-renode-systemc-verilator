"""Turn a flat binary into 32-bit little-endian words, one hex word per line ($readmemh)."""

import sys


def to_words(data: bytes) -> list[str]:
    data = data + bytes((-len(data)) % 4)
    return [f"{int.from_bytes(data[i:i + 4], 'little'):08x}" for i in range(0, len(data), 4)]


def main(argv: list[str]) -> int:
    with open(argv[1], "rb") as f:
        words = to_words(f.read())
    with open(argv[2], "w", encoding="ascii") as f:
        f.write("\n".join(words) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
