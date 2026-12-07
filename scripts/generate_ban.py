"""Generate read-only BAN street-name anchors for Manche from the official CSV."""
import csv
import gzip
import io
import json
import os
import urllib.request
from collections import defaultdict

URL = "https://adresse.data.gouv.fr/data/ban/adresses/latest/csv/adresses-50.csv.gz"
os.makedirs("assets", exist_ok=True)
request = urllib.request.Request(URL, headers={"User-Agent": "AdressageLibreManche/1.0"})
with urllib.request.urlopen(request, timeout=120) as response:
    raw = response.read()
groups = defaultdict(list)
with gzip.open(io.BytesIO(raw), "rt", encoding="utf-8-sig", newline="") as stream:
    for row in csv.DictReader(stream, delimiter=";"):
        name = (row.get("nom_voie") or "").strip()
        city = (row.get("nom_commune") or "").strip()
        citycode = (row.get("code_insee") or "").strip()
        street_id = (row.get("id_fantoir") or row.get("id_ban_toponyme") or name).strip()
        try:
            lat = float(row["lat"])
            lon = float(row["lon"])
        except (ValueError, TypeError, KeyError):
            continue
        if name and city and citycode.startswith("50") and -2.0 < lon < 0.0 and 48.3 < lat < 49.8:
            groups[(citycode, street_id, name, city)].append((lat, lon))
labels = []
for (citycode, street_id, name, city), coords in groups.items():
    # One label per distinct street and commune, at the median address position.
    coords.sort()
    lat = coords[len(coords)//2][0]
    lon = sorted(point[1] for point in coords)[len(coords)//2]
    labels.append([round(lat, 6), round(lon, 6), name, city, len(coords), citycode + "|" + street_id + "|" + name])
labels.sort(key=lambda x: (x[3], x[2]))
with open("assets/ban_manche.json", "w", encoding="utf-8") as out:
    json.dump({"schema": 1, "source": URL, "license": "Licence Ouverte 2.0", "kind": "ban_address_anchors", "labels": labels}, out, ensure_ascii=False, separators=(",", ":"))
print("Generated", len(labels), "BAN name anchors")
