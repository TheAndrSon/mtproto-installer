@echo off
chcp 65001 >nul
title MTProto Proxy Installer
powershell -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0MTProtoInstaller.ps1"
if errorlevel 1 pause
