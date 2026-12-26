"""Rebuild VehicleDetector.mlpackage: RF-DETR Nano (Apache 2.0, trained on COCO) for the Neural Engine.

    uv run --python 3.12 --with 'rfdetr==1.14.1' --with 'coremltools==9.0' App/VehicleBoxes/convert_model.py

Downloads the 366 MB training checkpoint, then stores the weights in 8 bits: 27 MB rather than 53, and
98% of the full model's boxes in 35 test frames.
"""
import shutil
import tempfile
from pathlib import Path

import coremltools as ct
import coremltools.optimize.coreml as cto
from rfdetr import RFDETRNano

OUT = Path(__file__).parent / "VehicleDetector.mlpackage"

with tempfile.TemporaryDirectory() as work:
    exported = RFDETRNano().export(output_dir=work, format="coreml", coreml_precision="float16",
                                   coreml_neural_engine=True, verbose=False)
    model = ct.models.MLModel(str(exported), skip_model_load=True)
    config = cto.OptimizationConfig(
        global_config=cto.OpLinearQuantizerConfig(mode="linear_symmetric", weight_threshold=2048))
    shutil.rmtree(OUT, ignore_errors=True)
    cto.linear_quantize_weights(model, config).save(str(OUT))
