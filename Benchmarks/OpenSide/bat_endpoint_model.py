"""Build and verify the rectangle-free R2 bat package for iPhone comparisons."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

SOURCE_ONNX_SHA256 = "5ad0a07df8c3b199825890c30739392ee9b159ba01140101a995c0bce36ea52d"
ENDPOINT_ONNX_SHA256 = "199df598e31db1ebe3dcabe95ddf1207046f49780b5462fbf2a66db17b708969"
SPEC = "Data/com.microsoft.OnnxRuntime/model.mlmodel"
WEIGHTS = "Data/com.microsoft.OnnxRuntime/weights/weight.bin"
STOCK_FILES = {
    "Manifest.json": "831a456ea44b3bc648efc8678b75aa6220aeae12041b286ccdd36491de811773",
    SPEC: "3976995a781e510a033c2bebba1bcba1dc0f3f69eb7ed22150d3f1c0f22d9c16",
    WEIGHTS: "88de6302db90d7fd88d8b5bbf15f1bdd4e05d59771762a230a7b2d1332416676",
}
ENDPOINT_FILES = {
    "Manifest.json": STOCK_FILES["Manifest.json"],
    SPEC: "afc9545aba7decd59cdc3cf905c41127080f6c308c39f0b46056860889b5c760",
    WEIGHTS: "5c511169c4188de507e3dbdbf3f61303b601af350fa6f02b8285d1d080b0e22d",
}
# The phone trial used the original exporter layout. Rebuilds use the same tensors and
# operation graph in stable constant order so independent exports also match byte for byte.
REBUILD_FILES = {
    "Manifest.json": STOCK_FILES["Manifest.json"],
    SPEC: "c43ae122a6f7d6d5c73096907b6cf02139e21a7b2837510578463de18c71a10a",
    WEIGHTS: "0ec652f8f53a8bceedae25f77d5f3a71deda5fa92aa94a7164e4ff151310ae9c",
}
INPUT_SHAPE = [1, 3, 768, 768]
OUTPUT_SHAPE = [1, 7, 12096]
CHANNELS = ["score", "tipX", "tipY", "tipConfidence", "knobX", "knobY", "knobConfidence"]
PACKAGE_NAME = "R2Bat.mlpackage"
RECEIPT_NAME = "endpoint-model.json"


def package_files(package):
    if not package.is_dir() or package.is_symlink():
        raise ValueError(f"Expected a local Core ML package at {package}")
    files = {}
    for path in package.rglob("*"):
        if path.is_symlink():
            raise ValueError(f"Unexpected symlink in model package: {path}")
        if path.is_file():
            files[path.relative_to(package).as_posix()] = hashlib.sha256(path.read_bytes()).hexdigest()
        elif not path.is_dir():
            raise ValueError(f"Unexpected model package entry: {path}")
    return files


def tree_digest(files):
    record = "".join(f"{files[name]}  {name}\n" for name in sorted(files))
    return hashlib.sha256(record.encode("utf-8")).hexdigest()


def expected_receipt(files):
    return {
        "release": "2026-11-19-r2",
        "sourceONNXSHA256": SOURCE_ONNX_SHA256,
        "candidateONNXSHA256": ENDPOINT_ONNX_SHA256,
        "sourcePackageTreeSHA256": tree_digest(STOCK_FILES),
        "candidatePackageTreeSHA256": tree_digest(files),
        "candidateFilesSHA256": files,
        "exporter": "ONNX Runtime 1.22.0 CoreMLExecutionProvider MLProgram ALL",
        "input": {"name": "images", "shape": INPUT_SHAPE, "dataType": "Float32"},
        "output": {"name": "output0", "shape": OUTPUT_SHAPE, "dataType": "Float32", "channels": CHANNELS},
        "storagePrecision": "Float32",
        "computePrecision": "Mixed (Float32, Int32)",
    }


def stage_endpoint_model(candidate_package: Path, stock_package: Path, destination: Path) -> dict:
    """Validate the source release and candidate, copy the latter, return build provenance."""
    if package_files(stock_package) != STOCK_FILES:
        raise ValueError("Stock R2Bat.mlpackage differs from the pinned R2 release")
    files = package_files(candidate_package)
    if files not in (ENDPOINT_FILES, REBUILD_FILES):
        raise ValueError("Endpoint model, weights or manifest differ from the verified export")
    receipt = expected_receipt(files)
    receipt_file = candidate_package.parent / RECEIPT_NAME
    if receipt_file.is_symlink() or json.loads(receipt_file.read_text()) != receipt:
        raise ValueError("Endpoint model receipt does not match its package")
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination.parent) as scratch:
        staged = Path(scratch) / PACKAGE_NAME
        shutil.copytree(candidate_package, staged)
        if package_files(staged) != files:
            raise ValueError("Staged bat model failed verification")
        previous = Path(scratch) / "previous.mlpackage"
        if destination.exists():
            destination.rename(previous)
        try:
            staged.rename(destination)
        except OSError:
            if previous.exists() and not destination.exists():
                previous.rename(destination)
            raise
    return receipt


def remove_rectangle(source):
    import onnx

    blob = source.read_bytes()
    if hashlib.sha256(blob).hexdigest() != SOURCE_ONNX_SHA256:
        raise ValueError("Source bat ONNX differs from the pinned R2 graph")
    model = onnx.load_from_string(blob)
    graph = model.graph
    head = graph.node[-1]
    expected = ["/model.23/Mul_2_output_0", "/model.23/Sigmoid_output_0", "/model.23/Reshape_10_output_0"]
    if head.op_type != "Concat" or list(head.input) != expected or list(head.output) != ["output0"]:
        raise ValueError("Bat output layout differs from R2")
    del head.input[0]
    graph.output[0].type.tensor_type.shape.dim[1].dim_value = OUTPUT_SHAPE[1]
    live = {"output0"}
    retained = []
    for node in reversed(graph.node):
        if live.intersection(node.output):
            retained.append(node)
            live.update(node.input)
    weights = [weight for weight in graph.initializer if weight.name in live]
    del graph.node[:]
    graph.node.extend(reversed(retained))
    del graph.initializer[:]
    graph.initializer.extend(weights)
    onnx.checker.check_model(model)
    result = model.SerializeToString()
    if hashlib.sha256(result).hexdigest() != ENDPOINT_ONNX_SHA256:
        raise ValueError("Unexpected retained ONNX graph or weights")
    return result


def manifest_entries(package):
    manifest = json.loads((package / "Manifest.json").read_bytes())
    entries = manifest["itemInfoEntries"]
    root = entries[manifest["rootModelIdentifier"]]
    return manifest["fileFormatVersion"], root, sorted(entries.values(), key=lambda item: item["path"])


def canonicalize_package(package):
    """Write the same Core ML operations and tensor values in deterministic storage order."""
    from coremltools.libmilstoragepython import _BlobStorageReader, _BlobStorageWriter
    from coremltools.proto import Model_pb2

    spec_path = package / SPEC
    spec = Model_pb2.Model.FromString(spec_path.read_bytes())
    block, = spec.mlProgram.functions["main"].block_specializations.values()
    constants = sorted((op for op in block.operations if op.type == "const"), key=lambda op: op.outputs[0].name)
    operations = constants + [op for op in block.operations if op.type != "const"]
    with tempfile.TemporaryDirectory(dir=package.parent) as scratch:
        source = _BlobStorageReader(str(package / WEIGHTS))
        out = Path(scratch) / "weight.bin"
        writer = _BlobStorageWriter(str(out))
        for op in operations:
            for _, value in sorted(op.attributes.items()):
                if value.WhichOneof("value") == "blobFileValue":
                    if value.blobFileValue.fileName != "@model_path/weights/weight.bin":
                        raise ValueError("Unknown external tensor storage")
                    tensor = source.read_float_data(value.blobFileValue.offset)
                    value.blobFileValue.offset = writer.write_float_data(tensor)
        del writer
        out.replace(package / WEIGHTS)
    del block.operations[:]
    block.operations.extend(operations)
    spec_path.write_bytes(spec.SerializeToString(deterministic=True))


def build(source, stock_package, output, coreml_python):
    import onnxruntime as ort

    if ort.__version__ != "1.22.0" or "CoreMLExecutionProvider" not in ort.get_available_providers():
        raise ValueError("Requires macOS with the stock ONNX Runtime 1.22.0 CoreMLExecutionProvider")
    if package_files(stock_package) != STOCK_FILES:
        raise ValueError("Stock R2Bat.mlpackage differs from the pinned R2 release")
    candidate = remove_rectangle(source)
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as scratch:
        tmp = Path(scratch)
        source_file = tmp / "endpoint.onnx"
        source_file.write_bytes(candidate)
        cache = tmp / "provider"
        cache.mkdir()
        opts = ort.SessionOptions()
        opts.intra_op_num_threads = 1
        opts.inter_op_num_threads = 1
        provider = {"ModelFormat": "MLProgram", "MLComputeUnits": "ALL",
                    "EnableOnSubgraphs": "0", "ModelCacheDirectory": str(cache.resolve())}
        session = ort.InferenceSession(str(source_file.resolve()), opts,
                                       providers=[("CoreMLExecutionProvider", provider), "CPUExecutionProvider"])
        for features, name, shape in [(session.get_inputs(), "images", INPUT_SHAPE),
                                      (session.get_outputs(), "output0", OUTPUT_SHAPE)]:
            if len(features) != 1 or (features[0].name, features[0].type, features[0].shape) != (name, "tensor(float)", shape):
                raise ValueError("Unexpected endpoint detector interface")
        manifests = list(cache.glob("*/*/model/Manifest.json"))
        if len(manifests) != 1:
            raise ValueError(f"Expected one complete Core ML partition, found {len(manifests)}")
        partition = manifests[0].parent
        mil = (partition / "compiled_model.mlmodelc/model.mil").read_text()
        if " images) {" not in mil or "} -> (output0);" not in mil:
            raise ValueError("Core ML partition does not span the original inputs and outputs")
        if manifest_entries(partition) != manifest_entries(stock_package):
            raise ValueError("Exported Core ML package layout differs from stock")
        artifacts = tmp / "artifacts"
        package = artifacts / PACKAGE_NAME
        package.mkdir(parents=True)
        # ORT creates random manifest UUIDs and emits constants in unordered iteration order.
        shutil.copy2(stock_package / "Manifest.json", package)
        shutil.copytree(partition / "Data", package / "Data")
        subprocess.run([coreml_python, str(Path(__file__).resolve()), "--normalize-coreml", str(package)], check=True)
        subprocess.run(["xcrun", "coremlcompiler", "compile", str(package), str(tmp)], check=True)
        metadata, = json.loads((tmp / "R2Bat.mlmodelc/metadata.json").read_text())
        for schema, name, shape in [("inputSchema", "images", INPUT_SHAPE), ("outputSchema", "output0", OUTPUT_SHAPE)]:
            feature, = metadata[schema]
            if (feature["name"], feature["dataType"], json.loads(feature["shape"])) != (name, "Float32", shape):
                raise ValueError(f"Unexpected compiled {schema}")
        if (metadata["storagePrecision"], metadata["computePrecision"]) != ("Float32", "Mixed (Float32, Int32)"):
            raise ValueError("Compiled model changed prediction or storage precision")
        files = package_files(package)
        if files != REBUILD_FILES:
            raise ValueError(f"Export disagrees with reference endpoint package: {files}")
        receipt = expected_receipt(files)
        (artifacts / RECEIPT_NAME).write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n")
        artifacts.rename(output)
    print(json.dumps(receipt, indent=2), flush=True)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--normalize-coreml"] and len(sys.argv) == 3:
        canonicalize_package(Path(sys.argv[2]))
        sys.exit(0)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-onnx", type=Path, required=True)
    parser.add_argument("--stock-package", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True, help="New artifact directory")
    parser.add_argument("--coreml-python", default=sys.executable, help="Python with coremltools protobuf bindings")
    args = parser.parse_args()
    build(args.source_onnx, args.stock_package, args.out, args.coreml_python)
