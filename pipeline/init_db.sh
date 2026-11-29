#!/bin/sh
set -e

echo "Running model / schema initialization..."
python /app/data/models.py

echo "Populating database with seed data (data/analysis/, see data/analysis/README.md)..."

# All manually defined as relevant
python -m data.populate \
  -s data/analysis/as_review_studies_relevant_with_info_20240101_00-00-00.csv

# Train, test, dev splits from manual dataset (human labels)
python -m data.populate \
  -p data/analysis/class_predictions_manual_20250127_00-00-00.csv

python -m data.populate \
  -p data/analysis/ner_bio_966_manual.jsonl

# Predictions (revision models) on rest of manually defined as relevant but not annotated
python -m data.populate \
  -p data/analysis/class_predictions_20240101_00-06-48_thresholded.csv

python -m data.populate \
  -p data/analysis/ner_predictions_20240101_00-00-27.csv

# Pubmed data automatically downloaded (1900/01/01-2026/10/31) and predicted with the revision models,
# with search string without study type restriction.
# Deduplicated against the manual set and ASReview-excluded records (PMID or DOI)

python -m data.populate \
  -s data/analysis/studies_relevant_deduplicated_excluded_20261031_00-00-00.csv

python -m data.populate \
  -p data/analysis/ner_predictions_20261031_00-01-01_dedup.csv

python -m data.populate \
  -p data/analysis/class_predictions_20261031_00-16-34_dedup_thresholded.csv


echo "Database initialization completed successfully."
