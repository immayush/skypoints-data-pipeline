import sys
from datetime import date

sys.path.insert(0, "python")
from normalize import load_all

df = load_all(
    {
        "AUS": "data/AUS.xlsx",
        "USA": "data/USA.xlsx",
        "IND": "data/IND.xlsx",
    },
    date.today(),
)
print(df.to_string())
df.to_csv("normalized_members.csv", index=False)