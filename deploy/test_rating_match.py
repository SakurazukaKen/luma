"""Invalid or overbroad metadata requests must fail before accessing NAS data."""
import base64
import unittest

import devices
import ratings


class RatingMatchTests(unittest.TestCase):
    def test_only_mac_can_ask_for_verified_primary_digests(self):
        self.assertIs(devices.handlers["mac"].get("ratings.match"), ratings.match)
        self.assertNotIn("ratings.match", devices.handlers["worker"])
        digest = base64.b64encode(bytes(32)).decode()
        stamp = {"epoch": 0, "token": "synthetic"}
        for photos in ([], [digest, digest], ["not a photo"], [True], [dict(path="a.jpg")],
                       [digest[:-2] + "B="], [base64.b64encode(i.to_bytes(32, "big")).decode() for i in range(257)]):
            self.assertEqual(ratings.match(None, None, dict(photos=photos, protection=stamp)), {"state": "invalid"})
        for payload in (dict(photos=[digest]), dict(photos=[digest], protection=stamp, path="/"),
                        dict(photos=[digest], protection=dict(stamp, epoch=True))):
            self.assertEqual(ratings.match(None, None, payload), {"state": "invalid"})

    def test_star_exchange_requires_protection_and_refuses_collections(self):
        for request in (dict(scope="stars"), dict(scope="stars", protection={}, edits=[dict(field="favorite")]),
                        dict(scope="stars", protection={}, edits=[], photos=[]), dict(scope="other")):
            self.assertEqual(ratings.sync(None, None, request), {"state": "invalid"})


if __name__ == "__main__":
    unittest.main()
