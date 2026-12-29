# SPDX-License-Identifier: MIT
"""Canonical quality-gate discovery of original owned transport controls."""
from pathlib import Path
import sys
sys.path.insert(0,str(Path(__file__).resolve().parents[4]/'tool/research_evaluation'))
from test_owned_original_model_exchange import OwnerBoundsTest, PhysicalCounterpartyTest
