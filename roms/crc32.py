import sys
import zlib

def crc32(data: bytes) -> int:
    """Calculate CRC32 using the standard library (fastest)."""
    return zlib.crc32(data) & 0xFFFFFFFF


# Example usage
if __name__ == "__main__":
    for path in sys.argv[1:]:
        with open(path, "rb") as f:
            print(f"{crc32(f.read()):08X}")
