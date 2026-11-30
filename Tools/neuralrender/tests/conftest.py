import sys
from pathlib import Path

# The tools import each other as plain modules (`import rooms`), as they do on Modal.
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
