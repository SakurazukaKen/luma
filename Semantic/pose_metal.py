"""Execute the fixed ViT-H ONNX encoder on Metal without hundreds of Core ML partitions.

The input graph is pinned by SHA-256 before parsing. Use the original ONNX
patch projection, camera and MHR decoder. The middle subgraph contains only
standard ONNX transformer operations; no source, weights or converted model
are written to disk.
"""


def encoder(graph, start, end, mx):
    import numpy as np
    from onnx import helper, numpy_helper

    constants = {v.name: numpy_helper.to_array(v) for v in graph.initializer}
    weights = {}
    instructions = []
    for node in graph.node:
        attrs = {a.name: helper.get_attribute_value(a) for a in node.attribute}
        inputs = tuple(node.input)
        out, = node.output
        if node.op_type == "Cast":
            # This export stores the matrices as FP16 but computes in FP32.
            if attrs["to"] != 1:
                raise ValueError("unsupported ViT-H dtype")
            weights[out] = mx.array(constants[inputs[0]]).astype(mx.float32)
            continue
        for name in inputs:
            if name in constants and name not in weights:
                x = constants[name]
                weights[name] = mx.array(x) if x.dtype.kind == "f" else x.tolist()
        instructions.append((node.op_type, inputs, attrs, out))

    def transformer(tensor):
        v = dict(weights)
        v[start] = mx.array(tensor)
        for op, inputs, attrs, out in instructions:
            a = v[inputs[0]]
            b = v[inputs[1]] if len(inputs) > 1 else None
            if op == "LayerNormalization":
                value = mx.fast.layer_norm(a, b, v[inputs[2]], attrs["epsilon"])
            elif op == "MatMul":
                value = a @ b
            elif op == "Add":
                value = a + b
            elif op == "Reshape":
                value = mx.reshape(a, tuple(b))
            elif op == "Transpose":
                value = mx.transpose(a, attrs["perm"])
            elif op == "Gather":
                value = a[b]
            elif op == "Mul":
                value = a * b
            elif op == "Div":
                value = a / b
            elif op == "Erf":
                value = mx.erf(a)
            elif op == "Softmax":
                value = mx.softmax(a, axis=attrs["axis"])
            else:
                raise ValueError("unexpected ViT-H operation")
            v[out] = value
        result = v[end]
        del v
        mx.eval(result)
        return np.asarray(result)
    return transformer


def prepare(weights, outputs):
    import onnx
    return prepare_model(onnx.load_model_from_string(weights), outputs)


def prepare_model(model, outputs):
    import mlx.core as mx
    import onnx
    import onnxruntime as ort
    if not mx.metal.is_available():
        raise RuntimeError("Metal unavailable")
    mx.set_default_device(mx.gpu)
    graph = onnx.utils.Extractor(model)
    options = ort.SessionOptions()
    options.intra_op_num_threads = 2

    def part(inputs, names):
        data = graph.extract_model(inputs, names).SerializeToString()
        return ort.InferenceSession(data, sess_options=options, providers=["CPUExecutionProvider"])

    start, end = "add_1", "layer_norm_64"
    patches = part(["image"], [start])
    decoder = part([end, "bbox_center", "bbox_scale", "affine", "image_size", "camera"], outputs)
    transform = encoder(graph.extract_model([start], [end]).graph, start, end, mx)

    def run(feed):
        features, = patches.run(None, {"image": feed["image"]})
        controls = {k: v for k, v in feed.items() if k != "image"}
        return decoder.run(outputs, {end: transform(features), **controls})
    return run
