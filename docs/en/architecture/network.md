# VMs and networking

## Startup sequence

The network daemon reserves a subnet and allocates leases for all NICs requested by the service. The runtime configures IP, MAC and gateway before VM creation. It installs names after creating the VM and before starting the application.

1. Activating the NIC makes names eligible for delivery to guests sharing a network in this project.
2. The new guest waits for its own `/etc/hosts` update. Failure prevents application start.
3. Existing guests update independently. Late replies cannot write into a successor connection.

Name resolution, direct IP connectivity, application readiness and group publication are separate observations.

## Disconnect and return

An interface stays reserved until the VM is confirmed stopped. If disconnect succeeds but updating other guests fails, retry the outstanding deliveries alone. When the network daemon changes, reconcile old leases with current attachments.

See [Networking](../reference/network) for NAT, host-only networks and port forwarding.
