# Books

Find a free book on your phone, tap once, and read it there or on your e-reader. The app is
[Calibre-Web-NextGen](https://github.com/new-usemame/Calibre-Web-NextGen). It searches
[Project Gutenberg](https://www.gutenberg.org), where most books are free of copyright
in the USA. Check the rules where you live.

## Install

Run the project's [setup](../README.md#install) with `-Books`. You can also add Books
later:

```powershell
powershell -ExecutionPolicy Bypass -File setup.ps1 -Books
```

Books then has its own card on Home. It asks for no password, because Tailscale tells the
app who you are. Later runs of the setup update the app and keep what you changed in it.

## Get a book

1. On Home, tap **Open** on the Books card.
2. Search for a title or an author, and tap a book.
3. Tap **Download EPUB**. If the app shows two of these buttons, use either one. **Your requests** shows how far
   it is. It took 21 seconds in a test.
4. Tap **Open book**, then **Read now**.

You can also add your own EPUB and PDF files with **Upload** in the library.

## Send it to an e-reader

| Reader | How |
|---|---|
| Kindle | Download the book on your phone or computer, and upload it to Amazon's [Send to Kindle](https://www.amazon.com/sendtokindle) |
| Kindle, straight from the app | In the menu behind your account, open **Admin** and give the app an e-mail account to send from. Add your Kindle's address in **My account**. Then allow that e-mail account at Amazon |
| Kobo and others | Download the book on your computer and copy it by cable |

This setup does not include syncing a Kobo without a cable.

## Files on the VM

| Path | What it holds |
|---|---|
| `/srv/media/books` | The books, as a normal Calibre library |
| `~/books/config` | The app's settings |

The app answers only on the network between this PC and the VM. It gets your name from
Tailscale, and trusts it, so programs and people that use this PC can open your library.
Other devices at home get no answer. Devices of other people on your Tailscale network see a
sign-in page. An nginx server in front of the app refuses other host names, and changes that
name another website as their origin. The app does not use the VPN, because Project
Gutenberg can block shared VPN addresses.

To try such requests, and some from a pretend device at home, run this on the
[VM](../plex/README.md#log-in-to-the-vm). Every line must say `pass`:

```
$ bash books/check-access.sh
pass  the owner gets in
pass  the owner can change something
pass  the pretend device reaches the VM
pass  no answer for no name
pass  no answer for admin
pass  no answer for you@example.com
pass  refused under the name website.example
...
```
