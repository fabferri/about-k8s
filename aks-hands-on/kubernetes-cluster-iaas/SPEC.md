# Purpose: Create Azure VMs to run a Kubernetes cluster in an IaaS environment.

Use the Azure subscription named Hybrid-PM-Test-2.
Use the Azure Resource Group named kube2.
Generate Azure CLI scripts to deploy Azure Ubuntu VMs running Ubuntu 24.04, each with 2 vCPUs and 8 GB of memory.
Resolve Canonical:ubuntu-24_04-lts:server:latest once to an exact regional image version for a fresh control plane.
Use the control plane's exact image version for every new worker, including workers added later, and verify new VMs use the requested image.
Do not automatically reimage or upgrade existing VMs.
Use Azure Custom Script Extensions to configure and deploy the Kubernetes cluster.
Use the Azure VM SKU Standard_D2as_v6.
Deploy the resources in the uksouth Azure region.
Read the VM administrator username from the .secret file.
Generate a 4096-bit RSA SSH key pair using generate-rsa-key.ps1 in the project root.
Protect and ignore the local private key; provision VMs with only the public key and disable password authentication.
Provide connect-vm.ps1 in the project root for RSA-authenticated SSH login over private IPs.
Keep public SSH blocked; the SSH client must connect from the allowed node subnet.
Derive the VM-family quota and vCPU requirement from the selected Azure SKU metadata.
Reject incompatible existing VM sizes, password authentication, or administrator/public-key identities; do not implicitly migrate or delete VMs.
Store the Azure subscription name, Resource Group name, VM SKU, Azure region in a file init.json

# Worker nodes
The Azure CLI script used to create worker nodes must be parameterised.
The input parameter specifies the number of Kubernetes worker VMs to create:
- creates one VM running as a Kubernetes worker node.
- creates two VMs running as Kubernetes worker nodes.
The implementation should support creating the specified number of worker nodes rather than being limited to one or two nodes.

## Kubernetes installation and configuration
Create two Custom Script Extension .sh scripts in the project:
- One for configuring the Kubernetes control-plane node.
- One for configuring Kubernetes worker nodes.
- Use the existing **k8scp.sh** and **k8sWorker.sh** files as references when creating the new Custom Script Extension scripts, but improve their reliability, structure, error handling, and maintainability.
- Configure the control-plane node so that it can also run application pods.
- Disable swap on every Kubernetes node, as required by kubeadm.
- Support either Cilium (default) or Flannel as the Kubernetes network plugin
- Make the network plugin configurable so that the user can select which plugin to deploy.
- Install Helm on the Kubernetes control-plane node.

## Deployment validation
- Monitor the deployment in a loop until the Kubernetes cluster deployment process has completed or failed.
- Automatically connect to the Azure VMs after deployment to validate the consistency and health of the Kubernetes configuration.
- Verify that the control-plane and worker nodes have successfully joined the cluster.
- Verify the status of the Kubernetes nodes, pods, system components, and selected network plugin.
- Use the official Kubernetes documentation at https://kubernetes.io/docs/home/ as the authoritative reference and ensure that the cluster deployment follows the current Kubernetes installation and configuration guidance.

## Create a Unit test
Create a unit test to validate the project



## Documentation
Create a README.md describing:
- The purpose and architecture of the project.
- Prerequisites.
- Azure resources created by the scripts.
- Project file structure.
- Required .secret configuration.
- RSA key generation, private-key protection, private-IP SSH login, and migration of existing VMs.
- How to deploy the control-plane node.
- How to create one or more worker nodes.
- How to select Cilium or Flannel.
- How to validate the Kubernetes cluster.
- How to access the cluster after deployment.
- Troubleshooting and clean-up instructions.

## Agent Execution Behaviour
Execute the project autonomously from start to finish.
Collect the administrator username from .secret and the RSA public key from .ssh\kube-iaas_rsa.pub to create the Azure VM administrator; do not use a VM password.
Collect to the Azure subscription and run the deployment
Do not request user confirmation between implementation steps.
Continue executing, testing, validating, and correcting the implementation until all requirements in this specification are satisfied.
After each significant operation, validate that the expected result was achieved.
If validation fails:
- Analyse the failure.
- Apply an appropriate correction.
- Re-run the failed operation.
- Re-run validation.
Continue this loop until the operation succeeds or a non-recoverable error is identified.
Do not consider successful command execution alone as completion; validate the resulting state.
Do not stop after generating the scripts. Run and validate the deployment where the execution environment permits it.
For Kubernetes deployment, continue until:
- The control-plane node is Ready.
- All requested worker nodes are Ready.
- The selected CNI is operational.
- Kubernetes system pods are healthy.
- A test pod can be successfully scheduled and run.
- Helm is installed and operational.
- Stop execution once all requirements and validation checks have passed