# ministudio-setup

Публичный установщик мини-студии. Здесь нет настроек и секретов: всё приватное приходит из
приватного репозитория и с Google Диска только после входа в GitHub и Google.

```powershell
irm https://raw.githubusercontent.com/youlikekz/ministudio-setup/v0.1.0/setup.ps1 | iex
```

Проверка без изменений:

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/youlikekz/ministudio-setup/v0.1.0/setup.ps1))) -Check
```
