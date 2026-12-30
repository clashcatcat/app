"""Generate the standalone resource fallback from the same bundle as the IPA."""

import plistlib
from pathlib import Path


def main():
    root = Path(__file__).resolve().parent
    bundle = root / "layout/Library/Application Support/BHT/BHTwitter.bundle"
    resources = {
        path.relative_to(bundle).as_posix(): path.read_bytes()
        for path in bundle.rglob("*")
        if path.is_file() and not any(part.startswith(".") for part in path.relative_to(bundle).parts)
    }
    if not resources.get("en.lproj/Localizable.strings"):
        raise SystemExit(f"Missing settings resources in {bundle}")
    data = plistlib.dumps(resources, fmt=plistlib.FMT_BINARY)
    header = "static const unsigned char nfbResources[] = {\n"
    header += "".join(
        ",".join(map(str, data[i:i + 32])) + ",\n"
        for i in range(0, len(data), 32)
    )
    header += "};\n"
    output = root / ".theos/generated/EmbeddedResources.h"
    output.parent.mkdir(parents=True, exist_ok=True)
    if not output.exists() or output.read_text() != header:
        output.write_text(header)


if __name__ == "__main__":
    main()
