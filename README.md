# ekd01navigation

This project provides Bluetooth communication functionality for EKD01 navigation displays.

## Getting Started on iPhone 13

To use this project on an iPhone 13:

### Option 1: Online Access (Recommended)
1. Open Safari browser on your iPhone 13
2. Navigate to: https://parkeringsplads.github.io/ekd01navigation/
3. Allow Bluetooth permissions when prompted
4. Select your EKD01 display from the device list

### Option 2: Local Development
1. Clone or download this repository
2. Start a local server (e.g., `python -m http.server 8000`)
3. Access the site on your iPhone via local network URL
4. Allow Bluetooth permissions when prompted
5. Select your EKD01 display from the device list

## Source Code Location

The source code for this project is available at: https://drive.google.com/drive/folders/124e5u3RbHZQ26_Ac_Ff3tyavlDngUT4t

This implementation was inspired by and based on discussions from: https://www.reddit.com/r/ebikes/comments/1heegcy/apps_similar_to_bikego_app/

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