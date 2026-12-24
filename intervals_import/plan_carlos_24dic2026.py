#!/usr/bin/env python3
"""Carreras de Carlos a bordo, 24-27 dic 2026. Todo por TIEMPO: en la caminadora el reloj
mide otra distancia y cerraba las series antes. Sin objetivo de ritmo, por lo mismo.
4000 m a 12.2 km/h = 19:40."""
import json
from pathlib import Path

CINTA = "Manda la caminadora, no el ritmo del reloj. Al guardar, corrige la distancia con la de la caminadora."
SUAVE = "Suave: tienes que poder conversar."

def ev(ds, code, name, desc, steps):
    return {"external_id": f"joseph-21k-{ds}-{code}", "category": "WORKOUT",
            "start_date_local": f"{ds}T00:00:00", "type": "Run", "name": name,
            "description": f"{desc} {CINTA}\n\n{steps}"}

serie = "- Serie a doce punto dos 19m40s intensity=interval"
plan = [
    ev("2026-12-24", "suave", "Rodaje suave 45'", SUAVE, "- Suave 45m intensity=active"),
    ev("2026-12-26", "calidad", "Calidad: 2 x 4000 m a 12.2 km/h",
       "Cada serie son 19:40 a 12.2 km/h, que son 4000 m en la caminadora. Sube la velocidad en los ultimos "
       "segundos de la pausa. Si la caminadora marca 4.00 km un poco antes o despues, pasa al siguiente paso "
       "con el boton de vuelta. Si el barco se mueve mucho, cambia el dia con Carlos.",
       "- Calentamiento 15m intensity=warmup\n\n" + serie + "\n- Pausa 3m intensity=recovery\n\n" + serie +
       "\n\n- Enfriamiento 10m intensity=cooldown"),
    ev("2026-12-27", "largo", "Largo suave 1h10", SUAVE, "- Suave 70m intensity=active"),
]
out = Path(__file__).with_suffix(".json")
out.write_text(json.dumps(plan, ensure_ascii=False, indent=1), encoding="utf-8")
print(out.name, len(plan))
