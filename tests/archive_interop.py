"""Exercise both directions of archive compatibility with isolated projects."""
import subprocess
import sys
import zipfile
from pathlib import Path
from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import backend_v2 as backend

if __name__ == "__main__":
    assert backend.GENERATIONS_DIR.resolve() == Path(sys.argv[2]).resolve() / "Pictures"
    pixels = [(99, 80, 41, 0), (80, 0, 7, 128), (255, 248, 30, 255)]
    projects = {}
    for name in ["旧形式", "写真"]:
        identity = backend.create_project(name)["id"]
        folder = Path(backend.project_row(identity)["package_path"])
        projects[name] = (identity, folder)
        image = Image.new("RGBA", (3, 1))
        image.putdata(pixels)
        image.save(folder / "Images/青.png")
        (folder / "Videos").mkdir()
        (folder / "Videos/test.mov").write_bytes(b"video" * 300000)
    with zipfile.ZipFile(Path(sys.argv[2]) / "unsafe.zip", "w") as unsafe:
        unsafe.writestr("写真.lisproject/../../escape", "bad")
    backend.archive_project(projects["旧形式"][0])
    subprocess.run([*sys.argv[1:], "archives"], check=True)
    identity = projects["写真"][0]
    with zipfile.ZipFile(backend.project_row(identity)["archive_path"]) as archive:
        assert "写真.lisproject/Images/青.lossless.webp" in archive.namelist(), archive.namelist()
        assert archive.testzip() is None
    backend.restore_project(identity)
    for identity, folder in projects.values():
        with Image.open(folder / "Images/青.png") as image:
            assert image.convert("RGBA").tobytes() == b"".join(map(bytes, pixels))
        assert (folder / "Videos/test.mov").read_bytes() == b"video" * 300000
    print("PASS: Swift and Python archive interoperability, Japanese names, exact RGBA, videos and corrupt ZIP recovery")
