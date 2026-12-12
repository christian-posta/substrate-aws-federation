# Gateway federation demo video

[gateway-federation.mp4](gateway-federation.mp4) (3 minutes 37 seconds) is the gateway walkthrough's steps 2 to 5, recorded live on 2026-12-10, when they were step 9 of a single walkthrough (so the video numbers them 9.1 to 9.15), on kind with Substrate v1.0.1, the patched AgentGateway (`awsfed-8e03973717`), and AWS us-west-2. It opens with the [gateway federation flow](../docs/diagrams/gateway-federation-flow.svg), runs every command in those steps as `./walkthrough.sh gateway --yes` printed it, and ends with the CloudTrail events from a few minutes later, since CloudTrail lags. The run's waits are shortened to a second, and each step stays on screen for eight seconds before the next starts. Nothing else is edited.

The files:

- `step9.cast` and `trail.cast`: the asciinema recordings of the two terminal sessions.
- `spec.json`: the order of title cards, the diagram, and recordings.
- `render.py`: replays the recordings through a terminal emulator (pyte), draws each frame with Pillow, and encodes the video with ffmpeg.
- `render.sh`: renders `gateway-federation.mp4` again, after creating `.venv` with pyte and Pillow.

To record again, after `./walkthrough.sh reset`, with asciinema installed:

```bash
asciinema rec --overwrite --cols 120 --rows 36 -c './walkthrough.sh gateway 2-5 --yes --no-setup' demo/step9.cast
asciinema rec --overwrite --cols 120 --rows 36 -c 'printf "\033[36m$ ./walkthrough.sh trail 15\033[0m\n\n"; ./walkthrough.sh trail 15' demo/trail.cast
demo/render.sh
```

Record `trail.cast` once CloudTrail shows both actors' exchanges, 5 to 15 minutes after the first recording.
