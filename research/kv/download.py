"""Fetch the exact model and dataset revisions used in this study into models/ and data/ (about 9.5 GB)."""
from huggingface_hub import hf_hub_download, snapshot_download

MODELS = {
    "Qwen/Qwen2.5-1.5B": "8faed761d45a263340a0528343f099c05c9a4323",
    "unsloth/Llama-3.2-1B": "9535bd9b1d1dea6acafbdc4813b728796aeb28da",
    "Qwen/Qwen2.5-0.5B": "060db6499f32faf8b98477b0a26969ef7d8b9987",          # early screening only
    "HuggingFaceTB/SmolLM2-1.7B": "effd688a12921b4cc83e3312b6feb579f70f9c71",  # early screening and traces only
}
DATA = [  # repository, revision, file, local directory
    ("Salesforce/wikitext", "b08601e04326c79dfdd32d625aee71d232d685c3", "wikitext-103-raw-v1/test-00000-of-00001.parquet", "data"),
    ("rajpurkar/squad", "7b6d24c440a36b6815f21b70d25016731768db1f", "plain_text/validation-00000-of-00001.parquet", "data/squad"),
    ("fancyzhx/ag_news", "eb185aade064a813bc0b7f42de02595523103ca4", "data/train-00000-of-00001.parquet", "data/ag_news"),
    ("fancyzhx/ag_news", "eb185aade064a813bc0b7f42de02595523103ca4", "data/test-00000-of-00001.parquet", "data/ag_news"),
    ("openai/gsm8k", "740312add88f781978c0658806c59bc2815b9866", "main/train-00000-of-00001.parquet", "data/gsm8k"),
    ("openai/gsm8k", "740312add88f781978c0658806c59bc2815b9866", "main/test-00000-of-00001.parquet", "data/gsm8k"),
]

if __name__ == "__main__":
    for repo, rev in MODELS.items():
        print(snapshot_download(repo, revision=rev, local_dir="models/" + repo.split("/")[1],
                                allow_patterns=["*.json", "*.safetensors", "*.txt"], ignore_patterns=["onnx/*", "runs/*"]))
    for repo, rev, name, where in DATA:
        print(hf_hub_download(repo, name, revision=rev, repo_type="dataset", local_dir=where))
