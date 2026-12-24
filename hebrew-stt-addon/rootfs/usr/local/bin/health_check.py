"""Exits 0 if the Wyoming server on port 10300 answers a Describe with its speech-to-text program."""
import asyncio
import sys

from wyoming.client import AsyncTcpClient
from wyoming.info import Describe, Info


async def main() -> int:
    async with AsyncTcpClient("127.0.0.1", 10300) as client:
        await client.write_event(Describe().event())
        while True:
            event = await asyncio.wait_for(client.read_event(), timeout=15)
            if event is None:
                return 1
            if Info.is_type(event.type):
                return 0 if Info.from_event(event).asr else 1


try:
    sys.exit(asyncio.run(main()))
except Exception:  # noqa: BLE001
    sys.exit(1)
