"""The Python side of the source mappings (docs/mapping/*.md).

Each Scripts/tests/test_contracts_<area>.py holds a dictionary CONTRACTS of
the rows its area checks through the scripts' own code:

    CONTRACTS = {
        "B9-05": (["all"], check_yadif_is_a_gpl_symbol),
        "B7-30": (["ja", "ko"], check_keywords_fit),
    }

each check called once per variant with the variant's name. MappingTests (in
the Swift tests) holds these ids and variants to the documents' rows.
"""


def hold(case, contracts):
    """Runs every row for every variant it names, as subtests of `case`."""
    for row, (variants, check) in contracts.items():
        for variant in variants:
            with case.subTest(row=row, variant=variant):
                check(variant)
