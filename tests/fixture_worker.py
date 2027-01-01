"""Deterministic test double implementing the actual MFLUX pipe protocol."""
import json
import sys
from PIL import Image

print('LISJSON {"event":"ready"}', flush=True)
for line in sys.stdin:
    command = json.loads(line)
    args = command["params"]
    event = {"event": "result", "request_id": command["request_id"]}
    if command["action"] == "generate":
        results = []
        for path, seed in zip(args["outputs"], args["seeds"]):
            Image.new("RGB", (args["width"], args["height"]), "blue").save(path)
            results.append(dict(output=path, seed=seed, generation_time=0.2, peak_memory_bytes=123456789))
        event["results"] = results
    else:
        with Image.open(args["image_path"]) as source:
            source.resize((source.width * 2, source.height * 2)).save(args["output_path"])
        event.update(output_path=args["output_path"], generation_time=0.2)
    print("LISJSON " + json.dumps(event), flush=True)
