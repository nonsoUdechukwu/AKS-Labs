import argparse
import json
import os

from azure.identity import AzureCliCredential
from azure.servicebus import ServiceBusClient, ServiceBusMessage


def main():
    parser = argparse.ArgumentParser(description="Send one GPU lab request")
    parser.add_argument("--seconds", type=int, default=60, choices=range(1, 601), metavar="1..600")
    args = parser.parse_args()
    credential = AzureCliCredential()
    try:
        with ServiceBusClient(os.environ["SB_HOST"], credential) as client:
            with client.get_queue_sender(queue_name=os.environ["SB_QUEUE"]) as sender:
                sender.send_messages(ServiceBusMessage(json.dumps({"seconds": args.seconds})))
        print(f"Sent one request for {args.seconds} seconds")
    finally:
        credential.close()


if __name__ == "__main__":
    main()
