Function New-PowerShellModule {
	<#
	.SYNOPSIS
	Create and plan a new powershell module.

	.DESCRIPTION
	This module assists the user in creating a new module with all the commands they want to start with and it also asks them to write descriptions for each command, parameters, pipeability, examples, etc. It also initilizes a git repository when it is finished.

	.EXAMPLE
	New-PowerShellModule -Name MyModuleName -Location -PublicCommands "New-PublicCommand","Delete-PublicCommand" -PrivateCommands New-PrivCmmd

	#>
	[CmdletBinding()]
	[Alias('nPSMod')]
	param(
		[string]$Name,
		[string]$Location,
		[string]$PublicCommands,
		[string]$PrivateCommands
	)

	#Create the folder for the module

	#Create the module manifest and the module file

	#Create the root folder structure

	#Create the public and private functions/commands and add them to the module manifest

	#Loop through each command and prompt the user for a synopsis, description, and examples

	#Initialize a git repository

	#Output the final module structure and location to the user when finished.

}
