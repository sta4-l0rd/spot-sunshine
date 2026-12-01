#!/usr/bin/env bash
set -euo pipefail

# Phase 30-desktop (part 1): install Xorg, XFCE, LightDM, Mesa/Vulkan tools, PipeWire, and capture test tools.
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y --no-install-recommends \
  xserver-xorg \
  xserver-xorg-core \
  x11-xserver-utils \
  x11-utils \
  xdotool \
  xfce4 \
  xfce4-terminal \
  lightdm \
  lightdm-gtk-greeter \
  dbus-x11 \
  mesa-utils \
  vulkan-tools \
  pipewire \
  pipewire-audio \
  pipewire-pulse \
  wireplumber \
  pulseaudio-utils \
  ffmpeg \
  python3-tk

