"""Print the KOKORO and POCKET tables of backend/voice_levels.py.

Two steps, both offline, playing nothing. Render with the app's venv, which has the
models' runtimes; measure with a throwaway venv holding the loudness standard's
implementation (`pip install mosqito matplotlib pyuff scipy numpy`):

    "$HOME/Library/Application Support/Yap/venv/bin/python" scripts/measure_voice_levels.py render /tmp/voices
    /tmp/measure-venv/bin/python scripts/measure_voice_levels.py measure /tmp/voices
"""
import os
import sys
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

os.environ["HF_HUB_OFFLINE"] = "1"
LIB = Path.home() / "Library/Application Support/Yap"
sys.path[:0] = [str(Path(__file__).resolve().parent.parent / "backend")]
sys.path.append(str(LIB / "hd-packages"))

import numpy as np  # noqa: E402


TEXTS = {
    "en": ["The new pages are ready for you to look at. I checked every link, and two of them still go to the old address. Tell me if you want those changed today.",
           "The report for this week is finished. Three names moved up, one dropped off the list, and the numbers for the others held steady.",
           "I need a decision from you. We can send it now and fix the small fault later, or we can wait until tomorrow and send it whole.",
           "Seventeen checks passed and one failed. The failure is in the form, where a long name pushes the button off the screen."],
    "es": ["Las páginas nuevas ya están listas para que las revises. Comprobé todos los enlaces y dos siguen apuntando a la dirección antigua.",
           "Se esperan lluvias por la tarde y viento fuerte cerca de la costa. Lleva una chaqueta y llámame cuando llegues.",
           "Diecisiete barcos pequeños pasaron junto al muelle. Nadie saludó, nadie gritó, y las gaviotas seguían discutiendo por el pan."],
    "fr-fr": ["Les nouvelles pages sont prêtes. J'ai vérifié tous les liens et deux d'entre eux mènent encore à l'ancienne adresse.",
              "De la pluie est prévue cet après-midi, avec du vent fort près de la côte. Prenez une veste et appelez-moi en arrivant.",
              "Dix-sept petits bateaux passaient devant le quai. Personne ne saluait, personne ne criait, et les mouettes se disputaient du pain."],
    "hi": ["नए पन्ने आपके देखने के लिए तैयार हैं। मैंने हर लिंक जाँच लिया है, और दो अभी भी पुराने पते पर जाते हैं।",
           "दोपहर के बाद बारिश होने की संभावना है। गर्म कपड़े साथ रखें और पहुँचने पर मुझे फ़ोन करें।",
           "सत्रह छोटी नावें घाट के पास से गुज़रीं। किसी ने हाथ नहीं हिलाया और पक्षी रोटी के लिए झगड़ते रहे।"],
    "it": ["Le nuove pagine sono pronte. Ho controllato tutti i collegamenti e due portano ancora al vecchio indirizzo.",
           "È prevista pioggia nel pomeriggio, con vento forte vicino alla costa. Porta una giacca e chiamami quando arrivi.",
           "Diciassette piccole barche passavano davanti al molo. Nessuno salutava, nessuno gridava, e i gabbiani litigavano per il pane."],
    "ja": ["あたらしいページのじゅんびができました。すべてのリンクをかくにんしましたが、ふたつはまだふるいばしょにつながっています。",
           "ごごからあめがふるそうです。あたたかいうわぎをもって、ついたらでんわしてください。",
           "ちいさなふねがみなとのまえをとおりました。だれもてをふらず、とりはパンをとりあっていました。"],
    "pt-br": ["As páginas novas estão prontas para você ver. Conferi todos os links e dois ainda levam ao endereço antigo.",
              "Há previsão de chuva à tarde, com vento forte perto do litoral. Leve um casaco e me ligue quando chegar.",
              "Dezessete barcos pequenos passaram pelo cais. Ninguém acenou, ninguém gritou, e as gaivotas brigavam por um pedaço de pão."],
    "cmn": ["新的页面已经准备好了。我检查了每一个链接，其中两个仍然指向旧的地址。",
            "下午可能会下雨，海边风很大。请带上一件外套，到了以后给我打电话。",
            "十七条小船从码头边漂过。没有人挥手，也没有人喊叫，海鸥还在争一块面包。"],
}


def render(out: Path):
    """Every voice's audio as its model returns it, one file per text (app venv)."""
    import server
    import voice_levels

    voice_levels.level = lambda samples, *_: samples      # before any gain
    out.mkdir(parents=True, exist_ok=True)
    server.engine = server.Engine(LIB / "models")
    server.engine.load()
    every = {"kokoro": server.engine.voices(), "pocket": [v for v, _ in server.pk_engine.voices()]}
    for engine, voices in every.items():
        for voice in voices:
            # Pocket reads English whatever the voice is tagged: only its English model is loaded.
            lang = server.lang_for_voice(voice) if engine == "kokoro" else "en"
            synth = server._segment_synth(server.SynthReq(text="-", voice=voice, engine=engine))
            for i, text in enumerate(TEXTS["en" if lang.startswith("en") else lang]):
                np.save(out / f"{engine}.{voice}.{i}.npy", synth(text))
            print(voice, flush=True)


def loudness(path: Path) -> float:
    """ISO 532-1 time-varying loudness (N5) of one file as a small speaker plays it, in
    phon: full scale is taken as 88 dB SPL, and what is below 180 Hz is dropped."""
    from mosqito.sq_metrics import loudness_zwtv
    from scipy import signal

    x = signal.resample_poly(np.load(path).astype(np.float64), 2, 1)          # 48 kHz
    x = signal.sosfilt(signal.butter(4, 180, "highpass", fs=48000, output="sos"), x)
    sones = loudness_zwtv(x * 10 ** ((88 - 94) / 20), 48000, field_type="free")[0]
    return float(40 + 10 * np.log2(np.percentile(sones, 95)))



def table(name, rows):
    print(f"{name}: dict[str, float] = {{")
    line = "   "
    for voice, value in sorted(rows.items()):
        item = f' "{voice}": {value:.1f},'
        if len(line) + len(item) > 92:
            print(line)
            line = "   "
        line += item
    print(line + "\n}")



def main():
    step, out = sys.argv[1], Path(sys.argv[2])
    if step == "render":
        return render(out)
    files = sorted(out.glob("*.npy"))
    with ProcessPoolExecutor(4) as pool:
        values = list(pool.map(loudness, files))
    rows = {}
    for f, value in zip(files, values):
        engine, voice, _ = f.name.split(".", 2)
        rows.setdefault(engine.upper(), {}).setdefault(voice, []).append(value)
    for name, voices in sorted(rows.items()):
        table(name, {v: float(np.mean(x)) for v, x in voices.items()})


if __name__ == "__main__":
    main()
