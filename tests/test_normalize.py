import sys, pathlib
sys.path.insert(0, str(pathlib.Path(__file__).parents[1] / "python"))
from datetime import date
import pandas as pd
from normalize import *

AS_OF = date(2024, 1, 15)

def test_us_unambiguous():
    assert parse_us_compact("6152022") == ParsedDate(date(2022, 6, 15), "OK")   # 61/5 impossible
    assert parse_us_compact("12282021") == ParsedDate(date(2021, 12, 28), "OK")

def test_us_ambiguous_is_flagged_not_trusted():
    p = parse_us_compact("1052022")  # 1/05 or 10/5
    assert p.status == "AMBIGUOUS" and p.value == date(2022, 1, 5)

def test_aus_invalid_month():
    assert parse_iso("2021-13-13").status == "INVALID"
    assert parse_iso("NULL").status == "NULL"

def test_ind_format():
    assert parse_dmy_dash("13-08-1982").value == date(1982, 8, 13)

def test_age_before_and_after_birthday():
    assert age_on(date(1985, 5, 3), date(2024, 5, 2)) == 38
    assert age_on(date(1985, 5, 3), date(2024, 5, 3)) == 39

def test_stale_boundary():
    assert stale(date(2023, 10, 16), AS_OF) is True     # 91 days -> stale
    assert stale(date(2023, 10, 17), AS_OF) is False    # exactly 90 days -> not stale
    assert stale(None, AS_OF) is None

def test_ids_are_prefixed_to_avoid_cross_country_collision():
    df = pd.DataFrame({"ID": ["1"], "Name": ["Sam"], "TierCode": ["PLT"],
                       "EnrollmentDate": ["6152022"], "FlightDate": ["8202022"]})
    out = normalise(df, "USA", AS_OF)
    assert out.member_id[0] == "USA-1" and out.dq_status[0] == "VALID"

def test_aus_bad_enrollment_rejected_and_null_dob_tolerated():
    df = pd.DataFrame({"Unique ID": ["1", "2"], "Member Name": ["Mike", "Jon"],
        "Tier Type": ["PLT", "GLD"], "Date of Birth": ["NULL", "1997-12-13"],
        "Date of Enrollment": ["2022-05-11", "2021-13-13"], "Date of Flight": ["2022-08-01", "2022-01-05"]})
    out = normalise(df, "AUS", AS_OF)
    assert list(out.dq_status) == ["VALID", "REJECT"]
    assert pd.isna(out.age[0])
