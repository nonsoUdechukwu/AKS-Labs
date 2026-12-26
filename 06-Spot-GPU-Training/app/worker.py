import json
import os
import time


def parse_request(message):
    payload = json.loads(str(message))
    if not isinstance(payload, dict):
        raise ValueError("request must be a JSON object")
    seconds = payload.get("seconds")
    if isinstance(seconds, bool) or not isinstance(seconds, int) or not 1 <= seconds <= 600:
        raise ValueError("seconds must be an integer between 1 and 600")
    return seconds


def train(seconds):
    import torch

    if not torch.cuda.is_available():
        raise RuntimeError("CUDA is unavailable; refusing to run the GPU lab on CPU")
    print(f"CUDA available: True; GPU: {torch.cuda.get_device_name(0)}", flush=True)
    model = torch.nn.Linear(512, 512).cuda()
    optimizer = torch.optim.SGD(model.parameters(), lr=0.01)
    features = torch.randn(256, 512, device="cuda")
    target = torch.randn(256, 512, device="cuda")
    deadline = time.monotonic() + seconds
    next_report = time.monotonic()
    steps = 0
    while time.monotonic() < deadline:
        optimizer.zero_grad()
        loss = torch.nn.functional.mse_loss(model(features), target)
        loss.backward()
        optimizer.step()
        steps += 1
        if time.monotonic() >= next_report:
            print(f"training steps: {steps}", flush=True)
            next_report = time.monotonic() + 15
    torch.cuda.synchronize()
    print(f"training complete: {steps} steps on CUDA", flush=True)


def process_message(receiver, message, renewer, trainer=train):
    seconds = parse_request(message)
    renewer.register(receiver, message, max_lock_renewal_duration=1200)
    print(f"processing request: {seconds} seconds", flush=True)
    trainer(seconds)
    receiver.complete_message(message)
    print("message completed", flush=True)


def main():
    from azure.identity import WorkloadIdentityCredential
    from azure.servicebus import AutoLockRenewer, ServiceBusClient

    credential = WorkloadIdentityCredential()
    try:
        with ServiceBusClient(os.environ["SB_HOST"], credential) as client:
            with client.get_queue_receiver(queue_name=os.environ["SB_QUEUE"]) as receiver:
                messages = receiver.receive_messages(max_message_count=1, max_wait_time=30)
                if not messages:
                    raise RuntimeError("no unlocked message was available")
                with AutoLockRenewer() as renewer:
                    process_message(receiver, messages[0], renewer)
    finally:
        credential.close()


if __name__ == "__main__":
    main()
