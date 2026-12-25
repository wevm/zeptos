---
'zeptos': patch
---

Added `zeptos/login`, whose `Login.create({ issuer })` signed in to a Claude or ChatGPT subscription from Node, saved the login where `zeptos login` saves it, and returned its credentials as a provider's `plan`, refreshing them past their deadline, and the `login()` plugin, which put that login on the client as `client.login`.
