#!/bin/bash
# Run it in the directory of the certificates, it replaces all of them there

for cert in ca client master slave1 maxscale; do
   sudo generate_new=true bash "$(dirname "${BASH_SOURCE[0]}")/generate-$cert.sh"
done
