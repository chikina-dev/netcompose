---
layout: home
hero:
  name: netcompose
  text: Static IPs for Linux containers on Mac
  tagline: Connect from macOS using the address you set in compose.yml. No port forwarding required.
  image:
    src: /pair.svg
    alt: A Mac, a server with a fixed address and a client with an automatic address on one virtual LAN
  actions:
    - theme: brand
      text: Install
      link: /en/guide/start
    - theme: alt
      text: Ping a container from macOS
      link: /en/guide/lab
features:
  - title: Connect two containers
    details: Assign 172.29.231.2 to server. From client you can also reach it by name.
    link: /en/guide/lab
  - title: Serve local HTML with nginx
    details: Mount a directory from your Mac and see your edits in the browser.
    link: /en/guide/development
  - title: Diagnose startup errors
    details: Find duplicate addresses and subnet conflicts using the CLI.
    link: /en/guide/recovery
---
