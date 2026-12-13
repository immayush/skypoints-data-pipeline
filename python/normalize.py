"""Normalise the three country extracts (AUS / USA / IND) into one canonical layout.

Each source has its own date format and column names; this module maps them to the
columns of stg.member_stg and tags every row with data-quality findings instead of
silently dropping or guessing.
"""
from __future__ import annotations
from dataclasses import dataclass, field
from datetime import date, datetime
from typing import Optional
import pandas as pd

TIERS = {"GLD", "SLV", "PLT"}


@dataclass
class ParsedDate:
    value: Optional[date]
    status: str  # OK | NULL | INVALID | AMBIGUOUS


def _valid(y: int, m: int, d: int) -> Optional[date]:
    try:
        return date(y, m, d)
    except ValueError:
        return None


def parse_iso(raw) -> ParsedDate:
    """AUS: YYYY-MM-DD (may contain impossible dates such as 2021-13-13)."""
    if raw is None or str(raw).strip() in ("", "NULL", "None", "nan", "NaT"):
        return ParsedDate(None, "NULL")
    if isinstance(raw, (datetime, pd.Timestamp)):
        return ParsedDate(raw.date(), "OK")
    try:
        return ParsedDate(datetime.strptime(str(raw).strip(), "%Y-%m-%d").date(), "OK")
    except ValueError:
        return ParsedDate(None, "INVALID")


def parse_dmy_dash(raw) -> ParsedDate:
    """IND: DD-MM-YYYY."""
    if raw is None or str(raw).strip() in ("", "NULL", "nan"):
        return ParsedDate(None, "NULL")
    try:
        return ParsedDate(datetime.strptime(str(raw).strip(), "%d-%m-%Y").date(), "OK")
    except ValueError:
        return ParsedDate(None, "INVALID")


def parse_us_compact(raw) -> ParsedDate:
    """USA: M/D/YYYY concatenated without separators or padding (6152022, 12282021).

    7-digit values can be M+DD or MM+D. If only one reading is a real date we take it;
    if both are real dates we pick M+DD but flag AMBIGUOUS so it is reviewed, not trusted.
    """
    if raw is None or str(raw).strip() in ("", "NULL", "nan"):
        return ParsedDate(None, "NULL")
    s = str(raw).strip()
    if s.endswith(".0"):  # Excel numeric cells
        s = s[:-2]
    if not s.isdigit() or not 5 <= len(s) <= 8:
        return ParsedDate(None, "INVALID")
    year, rest = int(s[-4:]), s[:-4]
    if len(rest) == 4:
        cands = [(int(rest[:2]), int(rest[2:]))]
    elif len(rest) == 3:
        cands = [(int(rest[0]), int(rest[1:])), (int(rest[:2]), int(rest[2]))]
    else:  # len 1 -> M D impossible; len 2 -> M, D single digits
        cands = [(int(rest[0]), int(rest[1]))] if len(rest) == 2 else []
    good = [d for m, dd in cands if (d := _valid(year, m, dd))]
    if not good:
        return ParsedDate(None, "INVALID")
    return ParsedDate(good[0], "OK" if len(good) == 1 else "AMBIGUOUS")


SOURCES = {
    "AUS": dict(country="AUS", id="Unique ID", name="Member Name", tier="Tier Type",
                dob="Date of Birth", enroll="Date of Enrollment", flight="Date of Flight",
                parse=parse_iso),
    "USA": dict(country="USA", id="ID", name="Name", tier="TierCode",
                dob=None, enroll="EnrollmentDate", flight="FlightDate", parse=parse_us_compact),
    "IND": dict(country="IND", id="ID", name="Name", tier="TierCode",
                dob="DOB", enroll="EnrollmentDate", flight="Flight Date", parse=parse_dmy_dash,
                member_type="Individual or Corporate"),
}


def age_on(dob: Optional[date], as_of: date) -> Optional[int]:
    if dob is None:
        return None
    return as_of.year - dob.year - ((as_of.month, as_of.day) < (dob.month, dob.day))


def stale(last_flight: Optional[date], as_of: date, days: int = 90) -> Optional[bool]:
    return None if last_flight is None else (as_of - last_flight).days > days


def normalise(df: pd.DataFrame, source: str, as_of: date) -> pd.DataFrame:
    cfg = SOURCES[source]
    parse = cfg["parse"]
    rows = []
    for i, r in df.iterrows():
        issues: list[str] = []
        enroll = parse(r[cfg["enroll"]])
        flight = parse(r[cfg["flight"]])
        dob = parse(r[cfg["dob"]]) if cfg["dob"] else ParsedDate(None, "NULL")
        for label, pd_ in (("enrollment", enroll), ("flight", flight), ("dob", dob)):
            if pd_.status in ("INVALID", "AMBIGUOUS"):
                issues.append(f"{label}_{pd_.status.lower()}")
        if enroll.status != "OK" and enroll.status != "AMBIGUOUS":
            issues.append("mandatory_enrollment_missing")
        if enroll.value and flight.value and flight.value < enroll.value:
            issues.append("flight_before_enrollment")
        tier = str(r[cfg["tier"]]).strip().upper()
        if tier not in TIERS:
            issues.append("tier_domain")
        if dob.value and not 0 <= age_on(dob.value, as_of) <= 120:
            issues.append("dob_implausible")
        rows.append({
            "source_country": cfg["country"],
            "source_member_id": str(r[cfg["id"]]).strip(),
            # IDs 1,2,3 repeat in every file -> not globally unique without the country prefix
            "member_id": f"{cfg['country']}-{str(r[cfg['id']]).strip()}",
            "member_name": r[cfg["name"]],
            "tier_code": tier,
            "enrollment_date": enroll.value,
            "last_flight_date": flight.value,
            "dob": dob.value,
            "member_type": r.get(cfg.get("member_type", ""), None) if cfg.get("member_type") else None,
            "age": age_on(dob.value, as_of),
            "stale_member": stale(flight.value, as_of),
            "dq_issues": ",".join(issues),
            "dq_status": "REJECT" if "mandatory_enrollment_missing" in issues else "VALID",
        })
    return pd.DataFrame(rows)


def load_all(paths: dict[str, str], as_of: date) -> pd.DataFrame:
    frames = [normalise(pd.read_excel(p, dtype=str), src, as_of) for src, p in paths.items()]
    return pd.concat(frames, ignore_index=True)
