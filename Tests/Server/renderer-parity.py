"""Reproduce the headless and Metal comparisons in isolated directories."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys

tests = Path(__file__).resolve().parent
root = tests.parents[1]
suites = ("renderer", "camera", "imaging")


def run(command, cwd=root, **options):
    subprocess.run(command, cwd=cwd, check=True, **options)


def prepare(folder):
    folder.mkdir(parents=True)
    binary = folder / "fixtures"
    sources = [root / "BORGVR-IO" / (name + ".swift") for name in
               ("Vector", "IOExtensions", "BORGVRMetaData", "BORGVRChannelInterpretation", "BorgVRASTCCodec")]
    run(["swiftc", "-O", *sources, tests / "RenderFixtures.swift", "-o", binary])
    run([binary], folder)
    binary.unlink()
    for name in ("head_32.data", "c60_32.data"):
        shutil.copyfile(root / name, folder / name)
    shutil.copyfile(tests / "comparison.tf2d", folder / "comparison.tf2d")


def render(folder, fixtures, binary, metal):
    shutil.copytree(fixtures, folder)
    for name in suites:
        script = tests / (name + "-comparison.gsc")
        print("Rendering", name, flush=True)
        if metal:
            run([binary], folder, env=dict(os.environ, BVR_REFERENCE_DIR=str(folder),
                                           BVR_REFERENCE_SCRIPT=str(script)), timeout=240)
        else:
            # Metal labels live in the UI, not in its exported image.
            headless = folder / script.name
            headless.write_text("showmeasurementlabels false\n" + script.read_text())
            run([binary, "-d", folder, "--gsc", headless], folder, timeout=240)


def compare(folder, reference):
    binary = folder / "compare"
    run(["swiftc", "-O", tests / "CompareRendererImages.swift", "-o", binary])
    failed = False
    for name in suites:
        with (folder / (name + ".csv")).open("w") as report:
            result = subprocess.run([binary, tests / (name + "-comparison.gsc"),
                                     reference, folder], stdout=report)
        print((folder / (name + ".csv")).read_text(), end="")
        failed |= result.returncode != 0
    failed |= (folder / "compare.measurement").read_bytes() != (reference / "compare.measurement").read_bytes()
    if failed:
        sys.exit("Renderer comparison outside tolerances or measurement mismatch")


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("action", choices=["prepare", "metal", "vulkan", "compare"])
    p.add_argument("directory", type=Path)
    p.add_argument("--fixtures", type=Path)
    p.add_argument("--binary", type=Path)
    p.add_argument("--reference", type=Path)
    args = p.parse_args()
    target = args.directory.resolve()
    if args.action == "prepare":
        prepare(target)
    elif args.action == "compare":
        if not args.reference:
            p.error("--reference is required")
        compare(target, args.reference.resolve())
    else:
        if not args.binary or not args.fixtures:
            p.error("--binary and --fixtures are required")
        render(target, args.fixtures.resolve(), args.binary.resolve(), args.action == "metal")
