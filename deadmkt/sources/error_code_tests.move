// F8-FIX (2026-07-06): per-module error-code uniqueness test.
//
// Move abort codes are module-scoped, so duplicates WITHIN a module make two
// different failures indistinguishable to every consumer decoding the code
// (node MR3 envelope, indexer, operators). This bit us once:
// escrow E_NOT_PROTOCOL_TOKEN and E_ALREADY_ACTIVE were both 24 (fixed the
// same day this test landed -- E_ALREADY_ACTIVE is now 26).
//
// MAINTENANCE RULE: when you add an error constant to any module, append its
// value to that module's vector below IN THE SAME COMMIT. The test then fails
// on any duplicate. Retired values stay listed as comments in the modules and
// are NOT reused; they are omitted here (a re-use would collide with a live
// value only if someone breaks the no-reuse rule -- list retirements below to
// make even that collide):
//   nft: 15 retired (E_BURN_COOLDOWN). settlement: 4, 10, 19 never used.
//   exits: 1, 2, 3 (beneficiary flow), 6 (E_BURN_COOLDOWN), 9
//   (E_PENDING_MINT_ACTIVE) retired. escrow: 5 retired.
//   tokens MktBurned reason 4 is an EVENT tag, not an abort code.
#[test_only]
module deadmkt::error_code_tests {

    use std::vector;

    /// Fails if any value appears twice in `codes`.
    fun assert_unique(codes: vector<u64>, module_tag: u64) {
        let len = vector::length(&codes);
        let i = 0;
        while (i < len) {
            let j = i + 1;
            while (j < len) {
                assert!(
                    *vector::borrow(&codes, i) != *vector::borrow(&codes, j),
                    // abort code encodes the module tag for fast triage
                    module_tag * 1000 + *vector::borrow(&codes, i)
                );
                j = j + 1;
            };
            i = i + 1;
        };
    }

    #[test]
    fun test_error_codes_unique_per_module() {
        // nft.move (retired: 15)
        assert_unique(vector[1, 2, 3, 6, 9, 10, 11, 12, 13, 14, 17, 18], 1);

        // escrow.move (retired: 5; E_ALREADY_ACTIVE renumbered 24 -> 26)
        assert_unique(vector[
            1, 2, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19,
            20, 21, 22, 23, 24, 25, 26,
        ], 2);

        // settlement.move (gaps 4, 10, 19 never used)
        assert_unique(vector[
            0, 1, 2, 3, 5, 6, 7, 8, 9, 11, 12, 13, 14, 15, 16, 17, 18, 20,
            21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36,
            37, 38,
        ], 3);

        // pool_config.move
        assert_unique(vector[
            1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18,
            19, 20, 21, 22, 23, 24,
        ], 4);

        // tokens.move
        assert_unique(vector[
            1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18,
            19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34,
            35, 36,
        ], 5);

        // exits.move (retired: 1, 2, 3, 6, 9)
        assert_unique(vector[4, 5, 7, 8, 10, 11, 12, 13], 6);

        // ops_treasury.move
        assert_unique(vector[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13], 7);
    }
}
