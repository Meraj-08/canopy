"""Clears provider keys and tokens from this machine before any other test module loads.

Discovery loads modules by name, so this one comes first. Modules that are often run alone import it too.
Names only: values are never read or shown.
"""

import os
import re
import unittest

CREDENTIAL = re.compile(r"(_API_KEY|_AUTH_TOKEN|_OAUTH_TOKEN|_APPLICATION_CREDENTIALS)$|^CANOPY_\w*(KEY|TOKEN)$")


def credentials() -> list[str]:
    return [name for name in os.environ if CREDENTIAL.search(name)]


for _name in credentials():
    del os.environ[_name]


class NoRealKeys(unittest.TestCase):
    def test_no_provider_key_is_present(self):
        self.assertEqual(credentials(), [])
