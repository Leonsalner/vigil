# Vigil 1.2

macOS 14 or later · Intel and Apple silicon

- Devin now participates in automatic refresh and the panel’s Refresh control. You can also run `vigil refresh devin --wait` to wait for Vigil to reread the local usage file.
- The Devin panel shows a shorter “Updated … ago” caption.

Devin is optional and off by default. When enabled, Vigil may briefly run the installed Devin CLI so Devin can update its own usage file. Refresh can still return the previous reading. The Devin CLI may renew its own login, and Vigil does not read or store credentials.
