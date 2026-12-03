"""Check the notices and checksums of the standalone Maven distribution."""

import hashlib
from pathlib import Path
import sys
import xml.etree.ElementTree as ET
from zipfile import ZipFile


ROOT = Path(__file__).resolve().parents[1]
NOTICES = {
    "JP2ForAndroid-LICENSE.txt": ROOT / "LICENSE",
    "OpenJPEG-LICENSE.txt": ROOT / "library/src/main/cpp/openjpeg/LICENSE",
}


def verify(staging):
    poms = list(staging.rglob("*.pom"))
    if len(poms) != 1:
        raise ValueError("Stage exactly one decoder version before checking its distribution.")
    pom = poms[0]
    model = ET.parse(pom).getroot()
    ns = {"m": "http://maven.apache.org/POM/4.0.0"}
    if len(model.findall("m:licenses/m:license", ns)) != 2:
        raise ValueError("The POM must identify both upstream licenses.")
    for suffix, prefix in ((".aar", "assets/incode-jp2/"),
                           ("-sources.jar", "META-INF/licenses/incode-jp2/")):
        archive = pom.with_name(pom.stem + suffix)
        with ZipFile(archive) as package:
            for name, source in NOTICES.items():
                if package.read(prefix + name) != source.read_bytes():
                    raise ValueError(f"{archive.name}: {name} differs from its upstream notice.")
    for artifact in pom.parent.iterdir():
        if artifact.suffix not in (".aar", ".jar", ".pom", ".module"):
            continue
        for algorithm in ("md5", "sha1", "sha256", "sha512"):
            actual = hashlib.new(algorithm, artifact.read_bytes()).hexdigest()
            expected = Path(str(artifact) + "." + algorithm).read_text().strip()
            if actual != expected:
                raise ValueError(f"{artifact.name}: incorrect {algorithm} checksum.")
    print(f"Verified both notices in the AAR and sources JAR, POM licenses, and all checksums: {pom.stem}")


if __name__ == "__main__":
    verify(Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "build/staging-repo")
