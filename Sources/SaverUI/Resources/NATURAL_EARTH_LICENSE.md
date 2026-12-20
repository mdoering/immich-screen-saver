# Natural Earth data

`ne_110m_countries.geojson` and `ne_50m_countries.geojson` are derived from the Natural Earth
"Admin 0 - Countries" datasets (1:110m and 1:50m), as published in
https://github.com/nvkelso/natural-earth-vector.

Natural Earth is in the public domain: "All versions of Natural Earth raster + vector map data
found on this website are in the public domain. You may use the maps in any manner, including
modifying the content and design, electronic dissemination, and offset printing. The primary
authors, Tom Patterson and Nathaniel Vaughn Kelso, and all other contributors renounce all
financial claim to the maps and invite you to use them for personal, educational, and
commercial purposes. No permission is needed to use Natural Earth. Crediting the authors is
unnecessary." (https://www.naturalearthdata.com/about/terms-of-use/)

Changes made for this project: properties reduced to `ISO_A2` (falling back to `ISO_A2_EH` where
the former is `-99`) and `NAME`, and coordinates rounded to 3 decimals. Disputed territories
without an ISO code keep `ISO_A2 = "-99"`.
