---
layout: home
hero:
  name: netcompose
  text: A virtual LAN for your Mac
  tagline: Define Linux containers, networks and static IPv4 addresses in Compose YAML. Connect directly from your Mac.
  image:
    src: /pair.svg
    alt: A Mac and two Alpine VMs on a shared virtual LAN
  actions:
    - theme: brand
      text: Install
      link: /en/guide/start
    - theme: alt
      text: Connect two VMs
      link: /en/guide/lab
features:
  - title: Static and automatic IPs
    details: Pin the server address and let the client take a free address.
    link: /en/reference/network
  - title: Resolve names at startup
    details: Guests get service names for shared networks in /etc/hosts before their apps start.
    link: /en/architecture/network
  - title: Recover interrupted work
    details: See what remains after a stop, restart or removal and how to resume it.
    link: /en/guide/recovery
---
