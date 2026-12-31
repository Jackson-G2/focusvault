"""File transcription for the explicitly selected OpenAI engine."""
import os

MODELS = ("gpt-transcribe", "gpt-4o-mini-transcribe")


class APIError(Exception):
    pass


def transcribe(path, model):
    import requests

    if model not in MODELS:
        raise ValueError("Unknown transcription model")
    try:
        with open(path, "rb") as audio, requests.post(
            "https://api.openai.com/v1/audio/transcriptions",
            headers={"Authorization": "Bearer " + os.environ["VAULTY_DICTATION_KEY"]},
            files={"file": ("dictation.wav", audio, "audio/wav")},
            data={"model": model, "response_format": "json"},
            timeout=(8, 85), allow_redirects=False,
        ) as response:
            if response.status_code in (401, 403):
                raise APIError("api_key_error")
            if response.status_code == 429:
                raise APIError("api_limit_error")
            if response.status_code != 200:
                raise APIError("api_error")
            text = response.json()["text"]
            if not isinstance(text, str):
                raise APIError("api_error")
            return text
    except (requests.RequestException, KeyError, ValueError) as exc:
        raise APIError("api_error") from exc
