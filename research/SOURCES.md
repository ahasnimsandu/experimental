# Research sources

Third-party clones used to decode the OPPO/realme vendor protocol. They are
**not** vendored into this repo (gitignored — clone them yourself):

| Source | What it gave us |
|---|---|
| `github.com/ajazahmed11/realme-ancctl` | exact frame encoder (`encode_oppo_message`), command ids (`0x0105/0x0106/0x010C/0x0404/0x0205…`) — written for Buds Air 5 |
| `github.com/Leaf-tk/OppoPods` | JADX-derived HeyMelody protocol notes: inner packet layout, response = cmd\|0x8000, **ANC bitmap payloads** (`01 01 01/02/04`, level bits `10/20/40/80`), official status codes (9/10/11/15/16), SPP UUIDs |
| `github.com/Dweep4269/WinMelody` | decompiled HeyMelody/realme Link sources (Windows companion research) |

Clone with:

```sh
cd research
git clone --depth 1 https://github.com/ajazahmed11/realme-ancctl.git
git clone --depth 1 https://github.com/Leaf-tk/OppoPods.git
git clone --depth 1 https://github.com/Dweep4269/WinMelody.git
```
