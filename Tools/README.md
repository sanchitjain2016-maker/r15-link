# Delhi NCR road and place data

© OpenStreetMap contributors, licensed under the Open Database License 1.0.
https://www.openstreetmap.org/copyright
https://opendatacommons.org/licenses/odbl/1-0/

DelhiNCR.bin and DelhiNCR.json are derived databases under ODbL 1.0.
Download Geofabrik India northern and central zone extracts from https://download.geofabrik.de/asia/india.html and install the Python osmium package. From the repository root run

    python Tools/roads.py App northern-zone-latest.osm.pbf central-zone-latest.osm.pbf

The extract covers 28.21–28.96 N and 76.76–77.73 E. This experimental graph filters roads and encodes a subset of turn restrictions. It cannot guarantee road legality, closures, signal coverage, or the signal for an individual lane. Mapped traffic signals have no phase or timing data. Follow actual signs and lights.
