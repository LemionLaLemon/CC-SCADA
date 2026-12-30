# Programmable Logic Controller
This directory is used to hold code for the Programmable Logic Controller

## IMPORTANT: Defaults
Redstone Relays will power off by default when a world is reloaded. Please use a latching circuit and proper logic to handle turning on something and turning off something, or make the the relay's powered off state whatever is safe. Example: for power plant clutches you DO NOT want to trip, you can use the redstone relay's output since it defaults to off and off means synchronized, otherwise if the signal is inverted your plant will trip off the grid on reload. Or if it is a process belt that should start off and wait on the PLC, invert the signal.

The PLC will attempt to pull from the last saved value then the default value in io.csv otherwise.

Digital logic generally should not be trusted heavily with safety critical equipment, and the circuit and PLC defaults should default to a safe state.