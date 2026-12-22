"""Copy Frame's runtime modules without the old machine-specific drive adapters."""
import ast
from pathlib import Path
import shutil
import sys


def stage(source, destination):
    for module in source.glob("*.py"):
        if module.name not in {"personal.py", "additions.py", "readonly.py"}:
            shutil.copyfile(module, destination / module.name)

    # MediaInput subclasses Reader. Preserve its implementation and imports verbatim.
    text = (source / "readonly.py").read_text(encoding="utf-8")
    nodes = ast.parse(text).body
    imports = [node for node in nodes if isinstance(node, (ast.Import, ast.ImportFrom))]
    reader, = [node for node in nodes if isinstance(node, ast.ClassDef) and node.name == "Reader"]
    body = "\n".join(ast.get_source_segment(text, node) for node in [*imports, reader])
    (destination / "readonly.py").write_text(body + "\n", encoding="utf-8")


if __name__ == "__main__":
    stage(*map(Path, sys.argv[1:]))
