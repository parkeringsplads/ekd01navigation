# ekd01navigation

This project provides Bluetooth communication functionality for EKD01 navigation displays.

## Getting Started on iPhone 13

To use this project on an iPhone 13:

1. Open Safari browser on your iPhone 13
2. Navigate to the project files using a local server (you'll need a tool like "Local Server" app or similar)
3. Click the connect button in the interface
4. Allow Bluetooth permissions when prompted
5. Select your EKD01 display from the device list

## Requirements

- iPhone 13 with iOS 13 or later
- Safari browser (Web Bluetooth API support)
- EKD01 navigation display paired with your iPhone via Bluetooth

## Files

- `bluetooth.js` - Bluetooth connection management
- `protocol.js` - Communication protocol implementation  
- `init-client.js` - Initialization sequence for the display
- `pairing.js` - Device pairing functionality
- `index.html` - Main web interface

## Important Notes for iOS

- iOS requires HTTPS or localhost for Web Bluetooth API to work
- You may need to use a local development server
- Safari must be used (not Chrome or other browsers)
- Some features might require additional permissions