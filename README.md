# asrr-mi100-fan

[English](README.md) | [한국어](README.ko.md)

A Zig daemon that drives the blower fans of two AMD Instinct MI100 cards from GPU temperature, on an ASRock Rack X470D4U2-2T (AST2500 BMC, firmware 1.83). The goal is low fan noise and a small temperature swing at the same time.

The BMC's automatic fan curve only sees CPU and board temperatures, not GPU temperatures. An MI100 reaches 90°C within a minute under load, and in automatic mode the fan stayed at 1600 RPM.

## Design

- One static binary (`mi100-fan`), no runtime dependencies. It talks to the BMC through ioctl on `/dev/ipmi0` (OEM NetFn `0x3a`), so `ipmitool` is not required.
- It controls a single fan header (FAN4 by default) where both GPU blowers are wired to one PWM signal through a Y cable.
- The whole program is one file, `src/main.zig` (about 340 lines).

## BMC OEM commands (verified on firmware 1.83)

| Command | Action | Data |
|---|---|---|
| `0x3a 0xd7` | read manual duty | 16 bytes (fans 1-16, percent) |
| `0x3a 0xd6` | write manual duty | 16 bytes, every value must be 20 or more |
| `0x3a 0xd9` | read fan mode | 16 bytes (0 = Default, 1 = Manual, 2 = Customized) |
| `0x3a 0xd8` | write fan mode | 16 bytes |

Writing a duty alone has no effect. The fan's mode must also be set to 1 (Manual). If any duty byte is below 20 (including 0), the BMC rejects the write with `Invalid data field`. Fan speed is read with the standard Get Sensor Reading command (sensor numbers `0x60` and `0x62` to `0x66`, value x 100 RPM).

## Control

The control input is the maximum, over both cards, of the junction temperature and (HBM temperature + 6). HBM is critical at 94°C and the junction at 100°C, so the offset equalizes the margin to each limit.

1. **Feedforward**: the duty is raised from 20% to 50% in proportion to the mean card power (40 W to 190 W). Temperature lags power, so this acts ahead of the temperature rise.
2. **PI correction**: adds or removes duty according to the deviation from the target (70°C by default), with anti-windup.
3. **Noise constraint**: duty is limited to 20-50%, and per 2 s period it may rise by 2% and fall by 1% at most.
4. **Clock ladder**: when the fan limit is not enough, the DPM states are reduced from `0 1 2` to `0 1`, then to `0` (by default only the first step is used: down at 85°C, back up below 78°C).
5. **Emergency**: at 97°C or above the duty goes to 100%, above the normal cap.
6. **Fail-safe**: on exit, error, or SIGTERM the fans are returned to BMC automatic mode and the clocks are restored. The systemd unit's `ExecStopPost` does the same.

At startup both cards are set to `manual` performance level, clock states `0 1 2` (max 731 MHz) and a 200 W power cap.

## Measurements (same fp16 matmul on both cards for 4 minutes, starting at 50°C junction)

Clock step-down threshold, fan capped at 50%:

| Step-down at | Peak junction | Overshoot | Late junction | Mean power |
|---|---|---|---|---|
| 90°C | 91°C | 3.6°C | 87.4°C | 155 W |
| 85°C (default) | 86°C | 1.7°C | 84.3°C | 148 W |
| 80°C | 85°C | 2.1°C | 82.9°C | 143 W |

Fan duty versus GPU temperature (power limits removed, about 290 W per card, time to reach 95°C junction): 92 s at 100%, 46 s at 80%, 32 s at 60%, 25 s at 40%. With one card at about 140 W and only FAN4 at 100%, the junction settled at 63°C. Raising only the radiator and case fans had almost no effect.

## Usage

```sh
zig build                       # default target: x86_64-linux-musl, ReleaseSafe
sudo install -m 755 zig-out/bin/mi100-fan /usr/local/bin/
sudo install -m 644 systemd/mi100-fan.service /etc/systemd/system/
sudo systemctl enable --now mi100-fan
```

```
mi100-fan status                 # per-fan mode, duty, RPM
mi100-fan set <1-6> <20-100>     # manual duty (FAN2 needs --force: it may be an AIO pump)
mi100-fan auto [1-6]             # return to BMC automatic mode
mi100-fan run [--t-set C] [--dmax %] [--dmin %] [--clk-down C] [--clk-up C] [--cap W]
```

## Warnings

- Tested only on one X470D4U2-2T with BMC firmware 1.83. The `0x3a` commands may mean something else on other boards or firmware, so run `status` (read-only) first.
- Running a pump header at a low duty can endanger a liquid-cooled CPU. Check your wiring before use. `set` refuses FAN2 without `--force`, but that is an assumption about one specific build.
- The 100°C junction and 94°C HBM limits are the values reported by amdgpu hwmon. This is software control only; the last line of protection is the GPU firmware throttle.
- Use at your own risk.

## License

MIT
