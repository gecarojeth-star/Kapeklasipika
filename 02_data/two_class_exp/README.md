# Two-class experiment (E2) data

Small text files only; no images, no GPS data.

- Sources (paths in manifest.csv are relative to the shared Drive folder `KapeKlasipika/`):
  - USK-Coffee two-class copy: `data set premium and defect only/data set/{train,val,test}/{premium,defect}`
  - Own Premium phone photos: `Own_dataset/Dataset/train/premium` (folder name has a trailing space)
- `manifest.csv`: one row per image (path, class, split, source, sha256, day, size_px, group, excluded)
- `split_seed.txt`: how the own photos were split
- `duplicates_report.csv`: near-duplicate pairs among own photos (phash distance <= 5)
- `excluded_files.csv`: exact duplicates removed from training/evaluation
