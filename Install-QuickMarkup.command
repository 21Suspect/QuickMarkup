#!/bin/bash
# Installs the latest QuickMarkup release into /Applications and launches it.
cd /tmp && curl -sLO https://github.com/21Suspect/QuickMarkup/releases/latest/download/QuickMarkup.zip && unzip -qo QuickMarkup.zip && rm -rf /Applications/QuickMarkup.app && mv QuickMarkup.app /Applications/ && xattr -dr com.apple.quarantine /Applications/QuickMarkup.app && open /Applications/QuickMarkup.app
