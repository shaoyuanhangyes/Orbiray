"""Merge enabled FFmpeg components into the pinned MPVKit registries, preserving the stock set."""
import pathlib
import re
import subprocess
import sys

for lib, unit, registries, archive in [
    ("libavcodec", "allcodecs", ["codec"], sys.argv[1]),
    ("libavcodec", "parsers", ["parser"], sys.argv[1]),
    ("libavformat", "allformats", ["demuxer", "muxer"], sys.argv[2]),
    ("libavfilter", "allfilters", ["filter"], sys.argv[3]),
]:
    symbols = subprocess.check_output(["nm", "-arch", "arm64", archive], text=True)
    refs = symbols.split("(" + unit + ".o):", 1)[1].split("\n\n", 1)[0]
    source = pathlib.Path("src", lib, unit + ".c").read_text()
    for registry in registries:
        path = pathlib.Path(lib, registry + "_list.c")
        listing = path.read_text()
        kind = re.search(r"static const (\w+) ", listing)[1]
        declared = re.findall(r"extern const " + kind + r"\s+(ff_\w+);", source)
        existing = set(re.findall(r" U _(ff_\w+)$", refs, re.M))
        stock = [name for name in declared if name in existing]
        if not stock:
            raise RuntimeError("Cannot resolve " + registry)
        names = dict.fromkeys(stock + re.findall(r"&(ff_\w+)", listing))
        path.write_text(listing.split("{")[0] + "{\n" + "".join("    &" + n + ",\n" for n in names) + "    NULL };\n")
        print(registry, len(stock), "->", len(names))
