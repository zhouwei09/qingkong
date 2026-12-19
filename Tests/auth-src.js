import {hmac} from '@noble/hashes/hmac'
import {sha256} from '@noble/hashes/sha256'
import {bytesToHex} from '@noble/hashes/utils'
window.sign=(secret,msg)=>bytesToHex(hmac(sha256,secret,msg))
